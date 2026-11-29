# optn64 core: software rasterizer and pixel pipeline (approximate RDP).
#
# Triangles: plane equations set up on the x87, scanline walk, attributes
# in 16.16 fixed point along a span, perspective-correct texture
# coordinates every 8 pixels (linear in between).  Pixels go through
# texture sampling, the colour combiner (A-B)*C+D, alpha compare, blender
# and depth test, and are written into the game's colour image in RDRAM.
# Pentium Pro baseline: integer + x87 only.

	.include "defs.inc"
	.include "rdp.inc"

	.set RDRAM_MASK, 0x007FFFFF
	.set DECAL_BIAS, 0x0200

	.bss
	.balign 64
	.globl zbuf, rgba16_lut, gfx_dbg_flags
	# debug-only switches (optn64-gfxreplay): 1 keep alpha-coverage pixels,
	# 2 no culling (gfx.s), 4 no depth test, 8 no blending
	.set GFXDBG_NOCVG, 1
	.set GFXDBG_NOCULL, 2
	.set GFXDBG_NOZ, 4
	.set GFXDBG_NOBLEND, 8
gfx_dbg_flags:	.space 4
zbuf:		.space 640*480*2	# own 16-bit depth, smaller = nearer
rgba16_lut:	.space 65536*4		# RGBA5551 -> bytes R,G,B,A

	# derived pipeline state (pp_setup); global for the DOS core's 3dfx
	# kernel, which maps it to the hardware and calls texel / cc_eval
	.globl pp_cc, pp_cycle, pp_two, pp_tex0, pp_tex1, pp_filt, pp_tlut
	.globl pp_zcmp, pp_zupd, pp_zdecal, pp_zprim, pp_acmp, pp_cvgsel
	.globl pp_force, pp_bl, pp_memrd, pp_t0, pp_t1
	# derived pipeline state (pp_setup)
pp_cc:		.space 16*4		# combiner input pointers, 2 cycles x 8
pp_cycle:	.space 4
pp_two:		.space 4		# 2-cycle mode
pp_tex0:	.space 4
pp_tex1:	.space 4
pp_filt:	.space 4		# 0 point, else bilinear
pp_tlut:	.space 4		# 0 none, 2 rgba16, 3 ia16
pp_zcmp:	.space 4
pp_zupd:	.space 4
pp_zdecal:	.space 4
pp_zprim:	.space 4
pp_acmp:	.space 4
pp_cvgsel:	.space 4
pp_force:	.space 4
pp_bl:		.space 8*4		# P A M B for cycle 0, then cycle 1
pp_memrd:	.space 4
pp_cvgmix:	.space 4		# this pixel blends by its alpha coverage
pp_shd:		.space 4		# shade read per pixel
pp_cxuse:	.space 4		# slots the combiner reads (bit per slot)
pp_smp0:	.space 4		# texel 0 / 1 sampled per pixel (pp_tex0 /
pp_smp1:	.space 4		# pp_tex1 less inputs the formula ignores)
pp_zsrc:	.space 4		# &pix_z or &prim_z
pp_zbias:	.space 4		# 0 or DECAL_BIAS
pp_astg:	.space 4		# alpha compare or alpha coverage stage
pp_nbl:		.space 4		# blends: 0, 1 (pp_bx) or 2 (and cycle 1's)
pp_fbr:		.space 4		# fb_read16 / 32
pp_fbw:		.space 4		# fb_write16 / 32
	.globl pp_tile
pp_tile:	.space 4		# tile number for TEXEL0
pp_t0:		.space 4		# tile pointers
pp_t1:		.space 4

	# per-pixel inputs
pix_addr:	.space 4		# guest byte address in the colour image
pix_zi:		.space 4		# index into zbuf
pix_step:	.space 4
fr_x:		.space 4		# fill: high ^ low half		# bytes per pixel (pix_at)
pix_z:		.space 4
pix_s:		.space 4		# 16.16 texels
pix_t:		.space 4
mem_c:		.space 4

	.text

# ------------------------------------------------------------------ kernel interface

# The raster kernel: what gfx.s, rdp.s and rcp.s call to draw and to show
# a frame.  The CPU kernel (this file, and vi_present in rcp.s) is the
# default; the DOS core's 3dfx driver (core/dos/voodoo.s) points these at
# its own kernel, which hands what the hardware cannot do back to the CPU
# kernel's entries.  Dispatch is per primitive, per TMEM load or per VI
# field, never per pixel.
	.data
	.balign 4
	.globl ras_nearest
	.ifndef NEAREST
	.set NEAREST, 0
	.endif
ras_nearest:	.long NEAREST		# filtered tiles sampled nearest (DOS: slow
					# machines; an approximation; OPTDEFS
					# --defsym NEAREST=1 for the shim)
	.globl rk_tri, rk_texrect, rk_fillrect, rk_tload, rk_present
rk_tri:		.long raster_tri	# (eax, edx, ecx = RV_* vertices)
rk_texrect:	.long raster_texrect	# ([esp+4] uly ulx lry lrx (10.2) tile flip)
rk_fillrect:	.long raster_fillrect	# ([esp+4] uly ulx lry lrx, pixels)
rk_tload:	.long rk_none		# a TMEM load from TIMG follows (all
					# registers preserved)
rk_present:	.long vi_present	# VI field: show the current image
	.text
rk_none:
ras_none:
	ret

# Frame skipping (an approximation, off unless ras_skip_n is set: DOS
# O64SKIP=n, or OPTDEFS --defsym SKIP=n): of every n+1 frames only the
# first is rasterized (the CPU kernel); the others' primitives are dropped.
# A frame starts when drawing moves to another screen image (one the VI has
# shown: sk_org); primitives into other images (depth, render-to-texture)
# are always drawn.  The images of dropped frames are remembered (sk_*),
# and the presenter keeps the screen as it is while the VI shows one of
# them.  Games that read their screen images back see stale contents.
	.ifndef SKIP
	.set SKIP, 0
	.endif
	.data
	.balign 4
	.globl ras_skip_n
ras_skip_n:	.long SKIP
	.bss
	.balign 4
	.globl sk_addr, sk_flag
ras_skip:	.space 4		# this frame's primitives are dropped
ras_cnt:	.space 4
sk_cur:		.space 4		# the screen image being drawn
sk_addr:	.space 4*4		# screen images lately drawn to ...
sk_flag:	.space 4*4		# ... by a dropped (1) or drawn frame
sk_next:	.space 4
sk_org:		.space 4*4		# VI origins lately shown
sk_onext:	.space 4
	.text
# ras_shown -- a VI field: remember its ORIGIN (keeps every register)
	.globl ras_shown
ras_shown:
	pushl %eax
	pushl %ecx
	movl vi_regs+1*4, %eax
	xorl %ecx, %ecx
1:	cmpl sk_org(,%ecx,4), %eax
	je 9f
	incl %ecx
	cmpl $4, %ecx
	jb 1b
	movl sk_onext, %ecx
	incl sk_onext
	andl $3, sk_onext
	movl %eax, sk_org(,%ecx,4)
9:	popl %ecx
	popl %eax
	ret
# ras_mark -- a primitive into cimg_addr: CF set when it is dropped (a
# screen image in a dropped frame); keeps every register (raster_tri's
# arguments are in eax, edx, ecx)
ras_mark:
	pushl %eax
	pushl %ecx
	pushl %edx
	movl cimg_addr, %edx
	xorl %ecx, %ecx			# a screen image? an origin within its
1:	movl sk_org(,%ecx,4), %eax	# first 64 KiB (the VI starts a row or
	subl %edx, %eax			# so in)
	cmpl $0x10000, %eax
	jb 2f
	incl %ecx
	cmpl $4, %ecx
	jb 1b
	jmp 8f				# no: drawn
2:	cmpl sk_cur, %edx		# another screen image: a new frame
	je 3f
	movl %edx, sk_cur
	movl ras_cnt, %eax
	incl %eax
	cmpl ras_skip_n, %eax
	jbe 4f
	xorl %eax, %eax
4:	movl %eax, ras_cnt
	testl %eax, %eax
	setnz %al
	movzbl %al, %eax
	movl %eax, ras_skip
3:	xorl %ecx, %ecx			# remember it
5:	cmpl sk_addr(,%ecx,4), %edx
	je 6f
	incl %ecx
	cmpl $4, %ecx
	jb 5b
	movl sk_next, %ecx
	incl sk_next
	andl $3, sk_next
	movl %edx, sk_addr(,%ecx,4)
6:	movl ras_skip, %eax
	movl %eax, sk_flag(,%ecx,4)
	testl %eax, %eax
	jz 8f
	popl %edx
	popl %ecx
	popl %eax
	stc
	ret
8:	popl %edx
	popl %ecx
	popl %eax
	clc
	ret

# ------------------------------------------------------------------ init

	.globl raster_init
raster_init:
	call bl_recip_init
	call cc_tab_init
	pushl %esi
	pushl %edi
	movl $bl_cvgmix, %esi
	movl $bx_cvg, %edi
	call bx_build
	popl %edi
	popl %esi
	pushl %ebx
	xorl %ebx, %ebx
1:	movl %ebx, %eax			# r
	shrl $11, %eax
	call exp5
	movl %eax, %ecx
	movl %ebx, %eax			# g
	shrl $6, %eax
	call exp5
	shll $8, %eax
	orl %eax, %ecx
	movl %ebx, %eax			# b
	shrl $1, %eax
	call exp5
	shll $16, %eax
	orl %eax, %ecx
	testl $1, %ebx			# a
	jz 2f
	orl $0xFF000000, %ecx
2:	movl %ecx, rgba16_lut(,%ebx,4)
	incl %ebx
	cmpl $65536, %ebx
	jb 1b
	movl $zbuf, %edi		# depth starts far
	movl $640*480/2, %ecx
	movl $0xFFFFFFFF, %eax
	rep stosl
	popl %ebx
	ret

exp5:	andl $31, %eax			# 5 -> 8 bits
	movl %eax, %edx
	shll $3, %eax
	shrl $2, %edx
	orl %edx, %eax
	ret

# ------------------------------------------------------------------ setup

	.section .rodata
	.balign 4
bl_cvgmix:	.long 0, 0, 1, 0	# P=IN A=IN_A M=MEM B=1-A
cc_a_map: .byte S_COMB,S_T0,S_T1,S_PRIM,S_SHADE,S_ENV,S_ONE,S_NOISE
	  .byte S_ZERO,S_ZERO,S_ZERO,S_ZERO,S_ZERO,S_ZERO,S_ZERO,S_ZERO
cc_b_map: .byte S_COMB,S_T0,S_T1,S_PRIM,S_SHADE,S_ENV,S_KEYC,S_K4
	  .byte S_ZERO,S_ZERO,S_ZERO,S_ZERO,S_ZERO,S_ZERO,S_ZERO,S_ZERO
cc_c_map: .byte S_COMB,S_T0,S_T1,S_PRIM,S_SHADE,S_ENV,S_KEYS,S_CMBA
	  .byte S_T0A,S_T1A,S_PRIMA,S_SHADEA,S_ENVA,S_LODF,S_PLODF,S_K5
	  .byte S_ZERO,S_ZERO,S_ZERO,S_ZERO,S_ZERO,S_ZERO,S_ZERO,S_ZERO
	  .byte S_ZERO,S_ZERO,S_ZERO,S_ZERO,S_ZERO,S_ZERO,S_ZERO,S_ZERO
cc_d_map: .byte S_COMB,S_T0,S_T1,S_PRIM,S_SHADE,S_ENV,S_ONE,S_ZERO
ac_abd_map: .byte S_COMB,S_T0,S_T1,S_PRIM,S_SHADE,S_ENV,S_ONE,S_ZERO
ac_c_map: .byte S_LODF,S_T0,S_T1,S_PRIM,S_SHADE,S_ENV,S_PLODF,S_ZERO
	.text

# ccslot(edi=&pp_cc entry, ebx=map, eax=field) -- store &px[map[field]]
# and flag texture use; with swap set, TEXEL0 and TEXEL1 trade places.
	.bss
cc_swap:	.space 4
	.text
ccslot:
	movzbl (%ebx,%eax), %eax
	cmpl $0, cc_swap
	je 3f
	cmpl $S_T0, %eax
	jne 1f
	movl $S_T1, %eax
	jmp 3f
1:	cmpl $S_T1, %eax
	jne 2f
	movl $S_T0, %eax
	jmp 3f
2:	cmpl $S_T0A, %eax
	jne 4f
	movl $S_T1A, %eax
	jmp 3f
4:	cmpl $S_T1A, %eax
	jne 3f
	movl $S_T0A, %eax
3:	cmpl $S_T0, %eax
	je 5f
	cmpl $S_T0A, %eax
	jne 6f
5:	movl $1, pp_tex0
6:	cmpl $S_T1, %eax
	je 7f
	cmpl $S_T1A, %eax
	jne 8f
7:	movl $1, pp_tex1
8:	leal px(,%eax,4), %eax
	movl %eax, (%edi)
	addl $4, %edi
	ret

	.macro CCF reg, shift, mask, map
	movl \reg, %eax
	shrl $\shift, %eax
	andl $\mask, %eax
	movl $\map, %ebx
	call ccslot
	.endm

	.globl pp_setup
pp_setup:
	pushl %ebx
	pushl %esi
	pushl %edi
	movl $0, pp_dirty
	movl om_h, %eax
	movl %eax, %edx
	shrl $OMH_CYCLE_SHIFT, %edx
	andl $3, %edx
	movl %edx, pp_cycle
	xorl %ecx, %ecx
	cmpl $1, %edx
	sete %cl
	movl %ecx, pp_two
	movl %eax, %edx
	shrl $OMH_FILT_SHIFT, %edx
	andl $3, %edx
	movl %edx, pp_filt
	movl %eax, %edx
	shrl $OMH_TLUT_SHIFT, %edx
	andl $3, %edx
	movl %edx, pp_tlut

	movl $0, pp_tex0
	movl $0, pp_tex1
	movl cc_w0, %esi
	movl cc_w1, %edx
	movl $pp_cc, %edi
	cmpl $0, pp_two
	je .Lone
	movl $0, cc_swap		# first cycle: cycle-0 fields
	CCF %esi, 20, 15, cc_a_map
	CCF %edx, 28, 15, cc_b_map
	CCF %esi, 15, 31, cc_c_map
	CCF %edx, 15, 7, cc_d_map
	CCF %esi, 12, 7, ac_abd_map
	CCF %edx, 12, 7, ac_abd_map
	CCF %esi, 9, 7, ac_c_map
	CCF %edx, 9, 7, ac_abd_map
	movl $1, cc_swap		# second cycle: TEXEL0 means texel 1
	jmp .Lc1
.Lone:	movl $0, cc_swap		# 1-cycle runs the cycle-1 fields
.Lc1:	CCF %esi, 5, 15, cc_a_map
	CCF %edx, 24, 15, cc_b_map
	CCF %esi, 0, 31, cc_c_map
	CCF %edx, 6, 7, cc_d_map
	CCF %edx, 21, 7, ac_abd_map
	CCF %edx, 3, 7, ac_abd_map
	CCF %edx, 18, 7, ac_c_map
	CCF %edx, 0, 7, ac_abd_map
	movl $0, pp_cxuse
	movl $pp_cc, %esi		# the per-pixel form
	movl $pp_cx, %edi
	call cx_build
	cmpl $0, pp_two
	je 1f
	movl $pp_cc+32, %esi
	movl $pp_cx+CX_SZ, %edi
	call cx_build
1:
	movl om_l, %eax
	xorl %ecx, %ecx
	testl $OML_ZCMP, %eax
	setnz %cl
	movl %ecx, pp_zcmp
	testl $OML_ZUPD, %eax
	setnz %cl
	movl %ecx, pp_zupd
	orl pp_zcmp, %ecx		# depth used: a pending clear now
	jz 2f
	pushl %eax
	call zc_flush
	popl %eax
2:	xorl %ecx, %ecx
	testl $OML_ZSRC, %eax
	setnz %cl
	movl %ecx, pp_zprim
	testl $OML_ACMP, %eax
	setnz %cl
	movl %ecx, pp_acmp
	testl $OML_CVGSEL|OML_CVGXA, %eax	# coverage from alpha
	setnz %cl
	movl %ecx, pp_cvgsel
	testl $OML_FORCEBL, %eax
	setnz %cl
	movl %ecx, pp_force
	movl %eax, %edx
	shrl $OML_ZMODE_SHIFT, %edx
	andl $3, %edx
	cmpl $3, %edx
	sete %cl
	movl %ecx, pp_zdecal
	# blender: P A M B per cycle
	movl %eax, %edx
	shrl $30, %edx
	movl %edx, pp_bl
	movl %eax, %edx
	shrl $26, %edx
	andl $3, %edx
	movl %edx, pp_bl+4
	movl %eax, %edx
	shrl $22, %edx
	andl $3, %edx
	movl %edx, pp_bl+8
	movl %eax, %edx
	shrl $18, %edx
	andl $3, %edx
	movl %edx, pp_bl+12
	movl %eax, %edx
	shrl $28, %edx
	andl $3, %edx
	movl %edx, pp_bl+16
	movl %eax, %edx
	shrl $24, %edx
	andl $3, %edx
	movl %edx, pp_bl+20
	movl %eax, %edx
	shrl $20, %edx
	andl $3, %edx
	movl %edx, pp_bl+24
	movl %eax, %edx
	shrl $16, %edx
	andl $3, %edx
	movl %edx, pp_bl+28
	# memory read needed if an active blend uses MEM colour or alpha
	xorl %ecx, %ecx
	movl $pp_bl, %esi
	call bl_uses_mem
	cmpl $0, pp_two
	je 1f
	movl $pp_bl+16, %esi
	call bl_uses_mem
1:	movl %ecx, pp_memrd
	movl $pp_bl, %esi		# the per-pixel form
	movl $pp_bx, %edi
	call bx_build
	movl $pp_bl+16, %esi
	movl $pp_bx+BX_SZ, %edi
	call bx_build
	# what is read per pixel: texels, shade (combiner or the blender's A)
	xorl %edx, %edx
	btl $S_T0, pp_cxuse
	adcl $0, %edx
	movl %edx, pp_smp0
	xorl %edx, %edx
	btl $S_T1, pp_cxuse
	adcl $0, %edx
	movl %edx, pp_smp1
	xorl %edx, %edx
	btl $S_SHADE, pp_cxuse
	adcl $0, %edx
	cmpl $2, pp_bl+4
	jne 2f
	movl $1, %edx
2:	cmpl $2, pp_bl+20
	jne 3f
	movl $1, %edx
3:	movl %edx, pp_shd
	movl $pix_z, pp_zsrc		# per-pixel forms of the flags
	cmpl $0, pp_zprim
	je 1f
	movl $prim_z, pp_zsrc
1:	movl $0, pp_zbias
	cmpl $0, pp_zdecal
	je 1f
	movl $DECAL_BIAS, pp_zbias
1:	movl pp_cvgsel, %eax		# coverage without FORCE_BL, or compare
	cmpl $0, pp_force
	je 1f
	xorl %eax, %eax
1:	orl pp_acmp, %eax
	movl %eax, pp_astg
	movl pp_force, %eax		# 2-cycle: 1 + FORCE_BL, else FORCE_BL
	addl pp_two, %eax
	movl %eax, pp_nbl
	movl $0, pp_cvgmix
	movl $fb_read16, pp_fbr
	movl $fb_write16, pp_fbw
	cmpl $3, cimg_size
	jne 1f
	movl $fb_read32, pp_fbr
	movl $fb_write32, pp_fbw
1:

	movl pp_tile, %eax		# tile pointers
	shll $6, %eax
	addl $tiles, %eax
	movl %eax, pp_t0
	movl pp_tile, %eax
	incl %eax
	andl $7, %eax
	shll $6, %eax
	addl $tiles, %eax
	movl %eax, pp_t1
	popl %edi
	popl %esi
	popl %ebx
	ret

bl_uses_mem:
	cmpl $1, (%esi)
	je 1f
	cmpl $1, 8(%esi)
	je 1f
	cmpl $1, 12(%esi)
	je 1f
	ret
1:	movl $1, %ecx
	ret

# ------------------------------------------------------------------ texels

# texel(ecx=tile, eax=s, edx=t) -> eax = R,G,B,A bytes
# Wrap per tile: clamp (bit 1, or mask 0), mirror (bit 0), mask.
	.globl texel
texel:
	pushl %ebx
	pushl %esi
	pushl %edi
	movl %ecx, %esi
	movzbl T_CMS(%esi), %ebx
	movzbl T_MASKS(%esi), %edi
	movl T_CLAMPS(%esi), %ecx
	call wrap
	xchgl %eax, %edx
	movzbl T_CMT(%esi), %ebx
	movzbl T_MASKT(%esi), %edi
	movl T_CLAMPT(%esi), %ecx
	call wrap
	xchgl %eax, %edx		# eax = s, edx = t
	jmp .Ltraw

# texel_raw(ecx=tile, eax=s, edx=t already wrapped) -> eax = R,G,B,A
texel_raw:
	pushl %ebx
	pushl %esi
	pushl %edi
	movl %ecx, %esi
.Ltraw:	movl %edx, %ebx			# row address
	imull T_LINE(%esi), %ebx
	addl T_TMEM(%esi), %ebx
	andl $1, %edx			# odd rows: 32-bit words swapped
	shll $2, %edx
	movzbl T_SIZE(%esi), %ecx
	cmpl $2, %ecx
	je .Lt16
	ja .Lt32
	cmpl $1, %ecx
	je .Lt8
	# 4 bpp
	movl %eax, %ecx
	shrl $1, %ecx
	addl %ebx, %ecx
	xorl %edx, %ecx
	andl $0xFFF, %ecx
	movzbl tmem(%ecx), %ecx
	testl $1, %eax
	jnz 1f
	shrl $4, %ecx
1:	andl $15, %ecx
	movzbl T_FMT(%esi), %eax
	cmpl $2, %eax
	je .Lci4
	cmpl $3, %eax
	je .Lia4
	movl %ecx, %eax			# I4
	imull $0x11111111, %eax		# i*17 in every byte
	jmp .Ltdone
.Lia4:	movl %ecx, %eax
	shrl $1, %eax			# 3-bit intensity
	movl %eax, %edx
	shll $5, %eax
	leal (%eax,%edx,4), %eax
	shrl $1, %edx
	orl %edx, %eax
	imull $0x00010101, %eax
	testl $1, %ecx
	jz .Ltdone
	orl $0xFF000000, %eax
	jmp .Ltdone
.Lci4:	movl T_PAL(%esi), %eax
	shll $4, %eax
	orl %ecx, %eax
	jmp .Ltlut
.Lt8:	leal (%ebx,%eax), %ecx
	xorl %edx, %ecx
	andl $0xFFF, %ecx
	movzbl tmem(%ecx), %ecx
	movzbl T_FMT(%esi), %eax
	cmpl $2, %eax
	je .Lci8
	cmpl $3, %eax
	je .Lia8
	movl %ecx, %eax			# I8
	imull $0x01010101, %eax
	jmp .Ltdone
.Lia8:	movl %ecx, %eax
	shrl $4, %eax
	imull $0x00111111, %eax		# intensity *17 in R,G,B
	andl $15, %ecx
	imull $17, %ecx
	shll $24, %ecx
	andl $0x00FFFFFF, %eax
	orl %ecx, %eax
	jmp .Ltdone
.Lci8:	movl %ecx, %eax
.Ltlut:	movl %eax, %ecx			# TLUT entry at 0x800 + i*8 (big-endian)
	shll $3, %ecx
	addl $0x800, %ecx
	andl $0xFFF, %ecx
	movzbl tmem(%ecx), %eax
	movzbl tmem+1(%ecx), %edx
	shll $8, %eax
	orl %edx, %eax
	cmpl $3, pp_tlut
	je .Lia16
	movl rgba16_lut(,%eax,4), %eax
	jmp .Ltdone
.Lt16:	leal (%ebx,%eax,2), %ecx
	xorl %edx, %ecx
	andl $0xFFF, %ecx
	movzbl tmem(%ecx), %eax
	movzbl tmem+1(%ecx), %edx
	shll $8, %eax
	orl %edx, %eax
	cmpb $3, T_FMT(%esi)
	je .Lia16
	movl rgba16_lut(,%eax,4), %eax
	jmp .Ltdone
.Lia16:	movl %eax, %ecx			# I in high byte, A in low
	shrl $8, %eax
	imull $0x00010101, %eax
	shll $24, %ecx
	orl %ecx, %eax
	jmp .Ltdone
.Lt32:	leal (%ebx,%eax,2), %ecx	# RG in the low half, BA in the high
	xorl %edx, %ecx
	andl $0x7FF, %ecx
	movzbl tmem(%ecx), %eax		# R
	movzbl tmem+1(%ecx), %edx	# G
	shll $8, %edx
	orl %edx, %eax
	movzbl tmem+0x800(%ecx), %edx	# B
	shll $16, %edx
	orl %edx, %eax
	movzbl tmem+0x801(%ecx), %edx	# A
	shll $24, %edx
	orl %edx, %eax
.Ltdone:
	popl %edi
	popl %esi
	popl %ebx
	ret

# wrap(eax=coord, ebx=cm, edi=mask, ecx=clamp limit) -> eax (only eax
# changes)
	.section .rodata
wrap_mask:	.long 0, 1, 3, 7, 0xF, 0x1F, 0x3F, 0x7F, 0xFF, 0x1FF, 0x3FF
	.long 0x7FF, 0xFFF, 0x1FFF, 0x3FFF, 0x7FFF
	.text
wrap:
	testl $2, %ebx
	jnz 1f
	testl %edi, %edi
	jnz 3f
1:	testl %eax, %eax		# clamp to [0, limit]
	jns 2f
	xorl %eax, %eax
2:	cmpl %ecx, %eax
	jle 3f
	movl %ecx, %eax
3:	testl %edi, %edi
	jz 5f
	testl $1, %ebx			# mirror on odd repeats
	jz 4f
	btl %edi, %eax
	jnc 4f
	notl %eax
4:	andl wrap_mask(,%edi,4), %eax
5:	ret

# ------------------------------------------------------------------ prepared tiles

# What sampling a tile needs per pixel, derived once per primitive
# (tp_prep): the coordinate shifts, the origin, wrap bounds / mirror bit /
# mask per axis, row addressing (a shift when the line is a power of two)
# and the texel decoder for the format.  ts_run then samples without
# calls into wrap / texel_raw and without per-texel format dispatch.
	.set TP_SH,	0	# bytes: s >> a, s << b, t >> c, t << d (0 none)
	.set TP_ULS,	4	# origin, 16.16
	.set TP_ULT,	8
	.set TP_SLO,	12	# along s: clamp low / high, mirror bit, mask
	.set TP_SHI,	16
	.set TP_SMIR,	20
	.set TP_SAND,	24
	.set TP_TLO,	28	# along t
	.set TP_THI,	32
	.set TP_TMIR,	36
	.set TP_TAND,	40
	.set TP_LSH,	44	# row = t << LSH, or t * LINE when LIM is set
	.set TP_LIM,	48
	.set TP_LINE,	52
	.set TP_TMEM,	56
	.set TP_XS,	60	# odd rows: s ^ XS (TMEM's 32-bit word swap)
	.set TP_PAL,	64	# palette << 4
	.set TP_DEC,	68	# decoder (eax = s, ecx = row, esi = tp) -> eax
	.set TP_ULSI,	72	# origin, texels (copy mode)
	.set TP_ULTI,	76
	.set TP_CKS,	80	# 3-point filter: s0, t0 of the texels below
	.set TP_CKT,	84
	.set TP_C00,	88	# their colours
	.set TP_C10,	92
	.set TP_C01,	96
	.set TP_C11,	100
	.set TP_C11V,	104	# c11 decoded
	.set TP_RAW,	108	# RGBA5551 source (RGBA16 / CI + RGBA16 TLUT):
				# the 16-bit texel itself (copy mode), else 0
	.set TP_BIL,	112	# the 3-point filter (pp_filt, not ras_nearest)
	.set TP_RND,	116	# nearest for a filtered tile: 0x8000 (round to
				# the texel whose centre is nearest), else 0
	.set TP_SZ,	120

	.bss
	.balign 4
tp0:	.space TP_SZ			# TEXEL0's tile
tp1:	.space TP_SZ			# TEXEL1's
ts_fs:	.space 4			# 3-point filter scratch
ts_ft:	.space 4
ts_x0:	.space 4
ts_x1:	.space 4
ts_r0:	.space 4
ts_wp:	.space 4			# weights of P, Q
ts_wq:	.space 4
ts_w0:	.space 4

	.section .rodata
	.balign 4
# decoders by size (4, 8, 16, 32 bpp) x kind (other, CI via an RGBA16
# TLUT, CI via an IA16 TLUT, IA)
tp_dec_tab:
	.long dec_i4, dec_ci4, dec_ci4ia, dec_ia4
	.long dec_i8, dec_ci8, dec_ci8ia, dec_ia8
	.long dec_rgba16, dec_rgba16, dec_rgba16, dec_ia16
	.long dec_rgba32, dec_rgba32, dec_rgba32, dec_rgba32
tp_raw_tab:
	.long 0, raw_ci4, 0, 0
	.long 0, raw_ci8, 0, 0
	.long raw_rgba16, raw_rgba16, raw_rgba16, 0
	.long 0, 0, 0, 0
tp_xs_tab:	.long 8, 4, 2, 2	# the 4-byte swap in texels, per size
i4_tab:	.long 0x00000000, 0x11111111, 0x22222222, 0x33333333
	.long 0x44444444, 0x55555555, 0x66666666, 0x77777777
	.long 0x88888888, 0x99999999, 0xAAAAAAAA, 0xBBBBBBBB
	.long 0xCCCCCCCC, 0xDDDDDDDD, 0xEEEEEEEE, 0xFFFFFFFF
ia4_tab: .long 0x00000000, 0xFF000000, 0x00242424, 0xFF242424
	.long 0x00494949, 0xFF494949, 0x006D6D6D, 0xFF6D6D6D
	.long 0x00929292, 0xFF929292, 0x00B6B6B6, 0xFFB6B6B6
	.long 0x00DBDBDB, 0xFFDBDBDB, 0x00FFFFFF, 0xFFFFFFFF
	.text

# tp_prep_all -- tp0 / tp1 for the tiles the combiner samples
tp_prep_all:
	pushl %edi
	cmpl $0, pp_smp0
	je 1f
	movl pp_t0, %ecx
	movl $tp0, %edi
	call tp_prep
1:	cmpl $0, pp_smp1
	je 2f
	movl pp_t1, %ecx
	movl $tp1, %edi
	call tp_prep
2:	popl %edi
	ret

# tp_prep(ecx=tile, edi=&tp)
tp_prep:
	pushl %ebx
	pushl %esi
	movl %ecx, %esi
	movzbl T_SHIFTT(%esi), %eax
	call tp_shift
	movl %eax, %edx
	shll $16, %edx
	movzbl T_SHIFTS(%esi), %eax
	call tp_shift
	orl %edx, %eax
	movl %eax, TP_SH(%edi)
	movl T_ULS(%esi), %eax
	shll $14, %eax
	movl %eax, TP_ULS(%edi)
	movl T_ULT(%esi), %eax
	shll $14, %eax
	movl %eax, TP_ULT(%edi)
	movl T_ULS(%esi), %eax
	shrl $2, %eax
	movl %eax, TP_ULSI(%edi)
	movl T_ULT(%esi), %eax
	shrl $2, %eax
	movl %eax, TP_ULTI(%edi)
	movl $0x7FFFFFFF, TP_CKS(%edi)	# (no s0 is this: none cached)
	movl $0, TP_C11V(%edi)
	movzbl T_CMS(%esi), %eax
	movzbl T_MASKS(%esi), %edx
	movl T_CLAMPS(%esi), %ecx
	leal TP_SLO(%edi), %ebx
	call tp_wrap
	movzbl T_CMT(%esi), %eax
	movzbl T_MASKT(%esi), %edx
	movl T_CLAMPT(%esi), %ecx
	leal TP_TLO(%edi), %ebx
	call tp_wrap
	movl T_LINE(%esi), %eax		# rows
	movl %eax, TP_LINE(%edi)
	movl $1, TP_LIM(%edi)
	movl $0, TP_LSH(%edi)
	testl %eax, %eax
	jz 1f
	leal -1(%eax), %edx
	testl %edx, %eax
	jnz 1f
	bsfl %eax, %eax			# a power of two: shift
	movl %eax, TP_LSH(%edi)
	movl $0, TP_LIM(%edi)
1:	movl T_TMEM(%esi), %eax
	movl %eax, TP_TMEM(%edi)
	movl T_PAL(%esi), %eax
	shll $4, %eax
	movl %eax, TP_PAL(%edi)
	movzbl T_SIZE(%esi), %ecx	# decoder
	andl $3, %ecx
	movl tp_xs_tab(,%ecx,4), %eax
	movl %eax, TP_XS(%edi)
	shll $2, %ecx			# kind: 0 other, 1 CI, 2 CI (IA TLUT), 3 IA
	movzbl T_FMT(%esi), %eax
	cmpl $3, %eax
	jne 2f
	orl $3, %ecx
	jmp 3f
2:	cmpl $2, %eax
	jne 3f
	movl $1, %eax			# CI: by an RGBA16 TLUT, or IA16
	cmpl $3, pp_tlut
	jne 4f
	movl $2, %eax
4:	orl %eax, %ecx
	call pal_check			# the decoded palette
3:	movl tp_dec_tab(,%ecx,4), %eax
	movl %eax, TP_DEC(%edi)
	movl tp_raw_tab(,%ecx,4), %eax
	movl %eax, TP_RAW(%edi)
	xorl %eax, %eax			# sampler: the filter, or nearest
	xorl %edx, %edx
	cmpl $0, pp_filt
	je 5f
	cmpl $0, ras_nearest
	jne 6f
	incl %eax
	jmp 5f
6:	movl $0x8000, %edx
5:	movl %eax, TP_BIL(%edi)
	movl %edx, TP_RND(%edi)
	popl %esi
	popl %ebx
	ret

# The TLUT decoded (256 entries at 0x800 + i*8, RGBA16 or IA16 by pp_tlut)
# into pal_tab, again only after a TMEM load that may reach the TLUT (tlut_gen) or a mode change:
# CI texels are then one 1 KiB table read instead of two TMEM bytes and
# a read of the 256 KiB rgba16_lut.
	.bss
	.balign 4
pal_tab:	.space 256*4
pal_gen:	.space 4
pal_mode:	.space 4		# pp_tlut it was decoded for, + 1
pal_ver:	.space 4		# rebuilds of pal_tab
	.globl pal16
pal16:		.space 256*4		# pal_tab packed: alpha << 24 | RGBA5551 | 1
pal16_ver:	.space 4		# pal_ver it holds blocks of
pal16_ok:	.space 4		# bit per 16 entries: packed
	.text
pal_check:				# (keeps ecx, edx, esi, edi)
	movl pp_tlut, %eax
	incl %eax
	cmpl pal_mode, %eax
	jne 1f
	movl tlut_gen, %eax
	cmpl pal_gen, %eax
	jne 1f
	ret
1:	pushl %ebx
	pushl %ecx
	pushl %edx
	incl pal_ver
	movl pp_tlut, %eax
	incl %eax
	movl %eax, pal_mode
	movl tlut_gen, %eax
	movl %eax, pal_gen
	xorl %ebx, %ebx
2:	movl %ebx, %ecx
	cmpl $4, pal_mode		# pp_tlut 3: IA16
	je 3f
	call tlut_rgba
	jmp 4f
3:	call tlut_ia
4:	movl %eax, pal_tab(,%ebx,4)
	incl %ebx
	cmpl $256, %ebx
	jb 2b
	popl %edx
	popl %ecx
	popl %ebx
	ret

# tp_shift(eax=shift) -> eax = shr | shl << 8 (<= 10 right, else 16-n left)
tp_shift:
	cmpl $10, %eax
	jbe 1f
	negl %eax
	addl $16, %eax
	shll $8, %eax
1:	ret

# tp_wrap(eax=cm, edx=mask, ecx=clamp limit, ebx=&lo hi mirror mask):
# clamp to [0, limit] with the clamp bit or no mask, else no bounds;
# mirror on odd repeats with the mirror bit and a mask; mask
tp_wrap:
	movl $0x80000000, (%ebx)
	movl $0x7FFFFFFF, 4(%ebx)
	testl $2, %eax
	jnz 1f
	testl %edx, %edx
	jnz 2f
1:	movl $0, (%ebx)
	movl %ecx, 4(%ebx)
2:	movl $0, 8(%ebx)
	movl $-1, 12(%ebx)
	testl %edx, %edx
	jz 3f
	movl wrap_mask(,%edx,4), %ecx
	movl %ecx, 12(%ebx)
	testl $1, %eax
	jz 3f
	movl %edx, %ecx
	movl $1, %eax
	shll %cl, %eax
	movl %eax, 8(%ebx)
3:	ret

# TPWRAP reg, axis -- wrap a texel coordinate (as wrap does)
	.macro TPWRAP r, lo, hi, mir, msk
	cmpl \lo(%esi), \r
	jl .Lwlo\@
.Lwlob\@:
	cmpl \hi(%esi), \r
	jg .Lwhi\@
.Lwhib\@:
	testl \mir(%esi), \r
	jnz .Lwmi\@
.Lwmib\@:
	andl \msk(%esi), \r
	.pushsection .text, 1
.Lwlo\@: movl \lo(%esi), \r
	jmp .Lwlob\@
.Lwhi\@: movl \hi(%esi), \r
	jmp .Lwhib\@
.Lwmi\@: notl \r
	jmp .Lwmib\@
	.popsection
	.endm

# TPROW t -- \t = row address of wrapped row \t (clobbers ecx)
	.macro TPROW t
	cmpl $0, TP_LIM(%esi)
	jne .Lrim\@
	movl TP_LSH(%esi), %ecx
	shll %cl, \t
.Lrimb\@:
	addl TP_TMEM(%esi), \t
	.pushsection .text, 1
.Lrim\@: imull TP_LINE(%esi), \t
	jmp .Lrimb\@
	.popsection
	.endm

# TPODD t, out -- \out = XS for an odd row \t, else 0
	.macro TPODD t, out
	movl \t, \out
	andl $1, \out
	negl \out
	andl TP_XS(%esi), \out
	.endm

# ts_texel(esi=&tp, eax=s, edx=t texels, absolute) -> eax: one texel (copy
# mode, as texel_wrapped did)
ts_texel:
	subl TP_ULSI(%esi), %eax
	subl TP_ULTI(%esi), %edx
	jmp .Lts_pt

# ts_texel_raw(esi=&tp with TP_RAW, eax=s, edx=t texels, absolute) -> eax
# = the RGBA5551 texel
ts_texel_raw:
	subl TP_ULSI(%esi), %eax
	subl TP_ULTI(%esi), %edx
	TPWRAP %eax, TP_SLO, TP_SHI, TP_SMIR, TP_SAND
	TPWRAP %edx, TP_TLO, TP_THI, TP_TMIR, TP_TAND
	TPODD %edx, %ecx
	xorl %ecx, %eax
	TPROW %edx
	movl %edx, %ecx
	jmp *TP_RAW(%esi)

# ts_run(esi=&tp, eax=s, edx=t 16.16) -> eax = R,G,B,A (ecx, edx clobbered)
ts_run:
	cmpl $0, TP_SH(%esi)
	jne .Lts_sh
.Lts_shb:
	subl TP_ULS(%esi), %eax
	subl TP_ULT(%esi), %edx
	cmpl $0, TP_BIL(%esi)
	jne .Lts_bil
	addl TP_RND(%esi), %eax
	addl TP_RND(%esi), %edx
.Lts_int:
	sarl $16, %eax
	sarl $16, %edx
.Lts_pt:
	TPWRAP %eax, TP_SLO, TP_SHI, TP_SMIR, TP_SAND
	TPWRAP %edx, TP_TLO, TP_THI, TP_TMIR, TP_TAND
	TPODD %edx, %ecx
	xorl %ecx, %eax
	TPROW %edx
	movl %edx, %ecx
	jmp *TP_DEC(%esi)
	.pushsection .text, 1
.Lts_sh:
	movb TP_SH(%esi), %cl
	sarl %cl, %eax
	movb TP_SH+1(%esi), %cl
	shll %cl, %eax
	movb TP_SH+2(%esi), %cl
	sarl %cl, %edx
	movb TP_SH+3(%esi), %cl
	shll %cl, %edx
	jmp .Lts_shb
	.popsection

# N64 3-point filter: the triangle of texels nearer the sample point.
# The four coordinates are wrapped once (each wraps on its own).
.Lts_bil:
	testl $0xF800, %eax		# on a texel (no fraction either way): the
	jnz 1f				# filter gives that texel exactly
	testl $0xF800, %edx
	jz .Lts_int
1:	pushl %ebx
	pushl %edi
	pushl %ebp
	movl %eax, %ebx
	shrl $11, %ebx
	andl $31, %ebx
	movl %ebx, ts_fs
	movl %edx, %ecx
	shrl $11, %ecx
	andl $31, %ecx
	movl %ecx, ts_ft
	sarl $16, %eax
	sarl $16, %edx
	cmpl TP_CKS(%esi), %eax		# the same texels as the last sample (a
	jne .Lbil_miss			# magnified texture): only the weights
	cmpl TP_CKT(%esi), %edx		# change
	jne .Lbil_miss
	addl %ecx, %ebx
	cmpl $32, %ebx
	jb .Lbil_sel
	cmpl $0, TP_C11V(%esi)		# (c11 not decoded yet)
	jne .Lbil_sel
	jmp .Lbil_dec
.Lbil_miss:
	movl %eax, TP_CKS(%esi)
	movl %edx, TP_CKT(%esi)
.Lbil_dec:
	movl $0, TP_C11V(%esi)
	leal 1(%eax), %ebx
	TPWRAP %eax, TP_SLO, TP_SHI, TP_SMIR, TP_SAND
	TPWRAP %ebx, TP_SLO, TP_SHI, TP_SMIR, TP_SAND
	movl %eax, %ebp			# ebp = s0, ebx = s1 (wrapped)
	leal 1(%edx), %edi
	TPWRAP %edx, TP_TLO, TP_THI, TP_TMIR, TP_TAND
	TPWRAP %edi, TP_TLO, TP_THI, TP_TMIR, TP_TAND
	TPODD %edx, %eax
	movl %eax, ts_x0
	TPODD %edi, %eax
	movl %eax, ts_x1
	TPROW %edx
	movl %edx, ts_r0
	TPROW %edi			# edi = row 1
	movl ts_x0, %eax		# c00
	xorl %ebp, %eax
	movl ts_r0, %ecx
	call *TP_DEC(%esi)
	movl %eax, TP_C00(%esi)
	movl ts_x0, %eax		# c10
	xorl %ebx, %eax
	movl ts_r0, %ecx
	call *TP_DEC(%esi)
	movl %eax, TP_C10(%esi)
	movl ts_x1, %eax		# c01
	xorl %ebp, %eax
	movl %edi, %ecx
	call *TP_DEC(%esi)
	movl %eax, TP_C01(%esi)
	movl ts_fs, %eax
	addl ts_ft, %eax
	cmpl $32, %eax
	jb .Lbil_sel
	movl ts_x1, %eax		# c11 (upper triangle)
	xorl %ebx, %eax
	movl %edi, %ecx
	call *TP_DEC(%esi)
	movl %eax, TP_C11(%esi)
	movl $1, TP_C11V(%esi)
.Lbil_sel:
	pushl %esi
	movl ts_fs, %ebp
	movl ts_ft, %ecx
	leal (%ebp,%ecx), %eax
	cmpl $32, %eax
	jae .Lupper
	movl %ebp, ts_wp		# c00 + (c10 - c00)*fs + (c01 - c00)*ft
	movl %ecx, ts_wq
	movl TP_C00(%esi), %ebx
	movl TP_C10(%esi), %ecx
	movl TP_C01(%esi), %edx
	jmp .Lmix
.Lupper:				# c11 + (c01 - c11)*(32-fs) + (c10 - c11)*(32-ft)
	negl %ebp
	addl $32, %ebp
	movl %ebp, ts_wp
	negl %ecx
	addl $32, %ecx
	movl %ecx, ts_wq
	movl TP_C11(%esi), %ebx
	movl TP_C01(%esi), %ecx
	movl TP_C10(%esi), %edx
.Lmix:	# per channel base + ((P - base)*wp + (Q - base)*wq) >> 5, which is
	# (base*w0 + P*wp + Q*wq) >> 5 with w0 = 32 - wp - wq >= 0: two
	# channels at a time in 16-bit lanes (at most 255 * 32, no carries),
	# R,B then G,A; base %ebx, P %ecx, Q %edx
	movl $32, %eax
	subl ts_wp, %eax
	subl ts_wq, %eax
	movl %eax, ts_w0
	movl %ebx, %eax
	andl $0x00FF00FF, %eax
	imull ts_w0, %eax
	movl %ecx, %esi
	andl $0x00FF00FF, %esi
	imull ts_wp, %esi
	addl %esi, %eax
	movl %edx, %esi
	andl $0x00FF00FF, %esi
	imull ts_wq, %esi
	addl %esi, %eax
	shrl $5, %eax
	andl $0x00FF00FF, %eax		# R, B
	shrl $8, %ebx
	andl $0x00FF00FF, %ebx
	imull ts_w0, %ebx
	shrl $8, %ecx
	andl $0x00FF00FF, %ecx
	imull ts_wp, %ecx
	addl %ecx, %ebx
	shrl $8, %edx
	andl $0x00FF00FF, %edx
	imull ts_wq, %edx
	addl %edx, %ebx
	shll $3, %ebx			# (>> 5) << 8
	andl $0xFF00FF00, %ebx		# G, A
	orl %ebx, %eax
	popl %esi
	popl %ebp
	popl %edi
	popl %ebx
	ret

# decoders(eax=s, odd rows already swapped; ecx=row address; esi=tp)
# -> eax = R,G,B,A; ecx, edx clobbered
dec_i4:
	movl %eax, %edx
	shrl $1, %edx
	addl %edx, %ecx
	andl $0xFFF, %ecx
	movzbl tmem(%ecx), %ecx
	testl $1, %eax
	jnz 1f
	shrl $4, %ecx
1:	andl $15, %ecx
	movl i4_tab(,%ecx,4), %eax
	ret
dec_ia4:
	movl %eax, %edx
	shrl $1, %edx
	addl %edx, %ecx
	andl $0xFFF, %ecx
	movzbl tmem(%ecx), %ecx
	testl $1, %eax
	jnz 1f
	shrl $4, %ecx
1:	andl $15, %ecx
	movl ia4_tab(,%ecx,4), %eax
	ret
dec_ci4:				# (either TLUT mode: pal_tab)
dec_ci4ia:
	call ci4_index
	movl pal_tab(,%ecx,4), %eax
	ret
ci4_index:				# -> ecx = palette << 4 | index
	movl %eax, %edx
	shrl $1, %edx
	addl %edx, %ecx
	andl $0xFFF, %ecx
	movzbl tmem(%ecx), %ecx
	testl $1, %eax
	jnz 1f
	shrl $4, %ecx
1:	andl $15, %ecx
	orl TP_PAL(%esi), %ecx
	ret
dec_ci8:
dec_ci8ia:
	addl %eax, %ecx
	andl $0xFFF, %ecx
	movzbl tmem(%ecx), %ecx
	movl pal_tab(,%ecx,4), %eax
	ret
tlut_rgba:				# TLUT entry ecx at 0x800 + i*8 (big-endian)
	movzbl tmem+0x800(,%ecx,8), %eax
	movzbl tmem+0x801(,%ecx,8), %edx
	shll $8, %eax
	orl %edx, %eax
	movl rgba16_lut(,%eax,4), %eax
	ret
tlut_ia:
	movzbl tmem+0x800(,%ecx,8), %eax
	movzbl tmem+0x801(,%ecx,8), %edx
	jmp ia16
dec_i8:
	addl %eax, %ecx
	andl $0xFFF, %ecx
	movzbl tmem(%ecx), %eax
	movl %eax, %edx
	shll $8, %edx
	orl %edx, %eax
	movl %eax, %edx
	shll $16, %edx
	orl %edx, %eax
	ret
dec_ia8:				# intensity * 17 in R,G,B, alpha * 17
	addl %eax, %ecx
	andl $0xFFF, %ecx
	movzbl tmem(%ecx), %ecx
	movl %ecx, %eax
	shrl $4, %eax
	andl $15, %ecx
	movl i4_tab(,%eax,4), %eax
	movl i4_tab(,%ecx,4), %edx
	andl $0x00FFFFFF, %eax
	andl $0xFF000000, %edx
	orl %edx, %eax
	ret
dec_rgba16:
	leal (%ecx,%eax,2), %ecx
	andl $0xFFF, %ecx
	movzbl tmem(%ecx), %eax
	movzbl tmem+1(%ecx), %edx
	shll $8, %eax
	orl %edx, %eax
	movl rgba16_lut(,%eax,4), %eax
	ret
dec_ia16:
	leal (%ecx,%eax,2), %ecx
	andl $0xFFF, %ecx
	movzbl tmem(%ecx), %eax
	movzbl tmem+1(%ecx), %edx
ia16:					# eax = I, edx = A -> I,I,I,A
	shll $24, %edx
	movl %eax, %ecx
	shll $8, %ecx
	orl %ecx, %eax
	shll $8, %ecx
	orl %ecx, %eax
	orl %edx, %eax
	ret
raw_rgba16:				# (decoders without the RGBA16 expansion)
	leal (%ecx,%eax,2), %ecx
	andl $0xFFF, %ecx
	movzbl tmem(%ecx), %eax
	movzbl tmem+1(%ecx), %edx
	shll $8, %eax
	orl %edx, %eax
	ret
raw_ci4:
	call ci4_index
	jmp tlut_raw
raw_ci8:
	addl %eax, %ecx
	andl $0xFFF, %ecx
	movzbl tmem(%ecx), %ecx
tlut_raw:
	movzbl tmem+0x800(,%ecx,8), %eax
	movzbl tmem+0x801(,%ecx,8), %edx
	shll $8, %eax
	orl %edx, %eax
	ret
dec_rgba32:				# RG in the low half, BA in the high
	leal (%ecx,%eax,2), %ecx
	andl $0x7FF, %ecx
	movzwl tmem(%ecx), %eax
	movzwl tmem+0x800(%ecx), %edx
	shll $16, %edx
	orl %edx, %eax
	ret

# ------------------------------------------------------------------ combiner

# cc_eval(esi=&pp_cc[8 pointers]) -- COMB = (A-B)*C+D per channel, clamped
# to 0..255 without branches (masks; P5 has no cmov); the channels gather
# in %edi, alpha first.
	.macro CCCH ch, off
	movl \off(%esi), %eax
	movzbl \ch(%eax), %eax
	movl \off+4(%esi), %edx
	movzbl \ch(%edx), %edx
	subl %edx, %eax
	movl \off+8(%esi), %edx
	movzbl \ch(%edx), %edx
	movl %edx, %ecx
	shrl $7, %ecx
	addl %ecx, %edx			# 255 -> 256
	imull %edx, %eax
	sarl $8, %eax
	movl \off+12(%esi), %edx
	movzbl \ch(%edx), %edx
	addl %edx, %eax
	movl %eax, %ecx			# < 0: 0
	sarl $31, %ecx
	notl %ecx
	andl %ecx, %eax
	cmpl $256, %eax			# > 255: 255 (ecx = -1 if in range)
	sbbl %ecx, %ecx
	andl %ecx, %eax
	notl %ecx
	andl $255, %ecx
	orl %ecx, %eax
	.endm

	.globl cc_eval
cc_eval:
	pushl %edi
	CCCH 3, 16
	movl %eax, %edi
	CCCH 2, 0
	shll $8, %edi
	orl %eax, %edi
	CCCH 1, 0
	shll $8, %edi
	orl %eax, %edi
	CCCH 0, 0
	shll $8, %edi
	orl %eax, %edi
	movl %edi, px+S_COMB*4		# (after all reads: cycle 2 may read
	shrl $24, %edi			# cycle 1's COMB / CMBA)
	imull $0x01010101, %edi
	movl %edi, px+S_CMBA*4
	popl %edi
	ret


# ------------------------------------------------------------------ combiner, prepared

# The per-pixel combiner (cc_run) works from pp_cx, built by pp_setup from
# pp_cc: per cycle and per channel the four input bytes' addresses, with
# the alpha-replicated inputs (TEXEL0/1 alpha, SHADE alpha, COMBINED
# alpha) read as the alpha byte of their colour, so pp_pixel no longer
# replicates them; and per group (R,G,B / A) a kind: a copy when the
# result is an input (C = 0, A = B, or (A - 0) * 1 + 0), A * C when B and
# D are 0 (no clamp needed), else the full (A - B) * C + D.  Products come
# from a quarter-square table (a*c = q(a+c) - q(a-c), q(x) = x*x/4), the
# 0..255 clamp from a table.
	.set CX_KR,	0	# code for R,G,B
	.set CX_KA,	4	# code for A
	.set CX_P,	8	# 4 channels x A B C D byte addresses
	.set CX_NR,	72	# the kinds as numbers (cx_kind)
	.set CX_NA,	76
	.set CX_SZ,	80
	.bss
	.balign 4
pp_cx:		.space 2*CX_SZ
cc_out:		.space 4
qsq_lo:		.space 511*4		# q(-511) .. q(-1)
qsq:		.space 512*4		# q(0) .. q(511)
clamp8_lo:	.space 255		# -255 .. -1 -> 0
clamp8:		.space 511		# 0 .. 510 -> 0 .. 255
	.text

# cc_tab_init -- the product and clamp tables
cc_tab_init:
	movl $-511, %ecx
1:	movl %ecx, %eax
	imull %ecx, %eax
	shrl $2, %eax
	movl %eax, qsq(,%ecx,4)
	incl %ecx
	cmpl $512, %ecx
	jl 1b
	movl $-255, %ecx
2:	movl %ecx, %eax
	testl %eax, %eax
	jns 3f
	xorl %eax, %eax
3:	cmpl $255, %eax
	jle 4f
	movl $255, %eax
4:	movb %al, clamp8(%ecx)
	incl %ecx
	cmpl $511, %ecx
	jl 2b
	ret

# cx_build(esi=&pp_cc cycle (8 slot pointers), edi=&pp_cx cycle)
cx_build:
	pushl %ebx
	pushl %ebp
	xorl %ebp, %ebp			# channel
1:	xorl %ebx, %ebx			# input A B C D
2:	movl %ebp, %edx
	xorl %eax, %eax
	cmpl $3, %ebp
	jne 3f
	movl $4, %eax			# alpha: the second four
3:	addl %ebx, %eax
	movl (%esi,%eax,4), %eax
	call cx_addr
	movl %ebp, %ecx
	shll $2, %ecx
	addl %ebx, %ecx
	movl %eax, CX_P(%edi,%ecx,4)
	incl %ebx
	cmpl $4, %ebx
	jb 2b
	incl %ebp
	cmpl $4, %ebp
	jb 1b
	movl %esi, %ebx			# R,G,B kind
	xorl %ecx, %ecx
	call cx_kind
	movl %eax, CX_NR(%edi)
	movl cx_rgb(,%eax,4), %eax
	movl %eax, CX_KR(%edi)
	leal 16(%esi), %ebx		# A kind
	movl $3, %ecx
	call cx_kind
	movl %eax, CX_NA(%edi)
	movl cx_a(,%eax,4), %eax
	movl %eax, CX_KA(%edi)
	cmpl $2, CX_NR(%edi)		# R,G,B copied from one colour: a word
	jne 1f
	movl CX_P+12(%edi), %eax
	movl %eax, %ecx
	subl $px, %ecx
	testl $3, %ecx
	jnz 1f
	leal 1(%eax), %ecx
	cmpl CX_P+16+12(%edi), %ecx
	jne 1f
	incl %ecx
	cmpl CX_P+32+12(%edi), %ecx
	jne 1f
	movl $cx_copy3, CX_KR(%edi)
	cmpl $2, CX_NA(%edi)		# and its alpha: the whole word
	jne 1f
	incl %ecx
	cmpl CX_P+48+12(%edi), %ecx
	jne 1f
	movl $cx_copy4, CX_KR(%edi)
1:
	xorl %ebp, %ebp			# the inputs actually read, by slot
1:	movl CX_NR(%edi), %ecx
	cmpl $3, %ebp
	jne 2f
	movl CX_NA(%edi), %ecx
2:	movl %ebp, %ebx
	shll $4, %ebx
	leal CX_P(%edi,%ebx), %ebx
	cmpl $2, %ecx
	je 4f				# copy: D
	movl (%ebx), %eax		# A, C
	call cx_mark
	movl 8(%ebx), %eax
	call cx_mark
	cmpl $1, %ecx
	je 5f
	movl 4(%ebx), %eax		# general: B, D too
	call cx_mark
4:	movl 12(%ebx), %eax
	call cx_mark
5:	incl %ebp
	cmpl $4, %ebp
	jb 1b
	popl %ebp
	popl %ebx
	ret

# cx_mark(eax=input byte address) -- its slot into pp_cxuse
cx_mark:
	pushl %eax
	subl $px, %eax
	shrl $2, %eax
	btsl %eax, pp_cxuse
	popl %eax
	ret

# cx_addr(eax=slot pointer, edx=channel) -> eax = the input byte's address
cx_addr:
	cmpl $px+S_T0A*4, %eax
	je 1f
	cmpl $px+S_T1A*4, %eax
	je 2f
	cmpl $px+S_SHADEA*4, %eax
	je 3f
	cmpl $px+S_CMBA*4, %eax
	je 4f
	addl %edx, %eax
	ret
1:	movl $px+S_T0*4+3, %eax
	ret
2:	movl $px+S_T1*4+3, %eax
	ret
3:	movl $px+S_SHADE*4+3, %eax
	ret
4:	movl $px+S_COMB*4+3, %eax
	ret

# cx_kind(ebx=&4 slot pointers A B C D, ecx=first channel, edi=&cx) ->
# eax = 0 general, 1 A*C, 2 copy (from the D addresses; A's put there)
cx_kind:
	movl 8(%ebx), %eax
	cmpl $px+S_ZERO*4, %eax		# C = 0: D
	je 8f
	cmpl $px+S_LODF*4, %eax		# (LOD fraction: always 0, no mipmaps)
	je 8f
	movl (%ebx), %edx
	cmpl 4(%ebx), %edx		# A = B: D
	je 8f
	cmpl $px+S_ZERO*4, 4(%ebx)
	jne 7f
	cmpl $px+S_ZERO*4, 12(%ebx)
	jne 7f
	cmpl $px+S_ONE*4, %eax		# (A - 0) * 1 + 0: A
	je 5f
	movl $1, %eax
	ret
9:	movl $3, %eax			# D = B: between A and B, no clamp
	ret
5:	movl %ecx, %edx			# D addresses = A addresses
	shll $4, %edx
	movl $48, %ecx			# R,G,B: channels 0-2; A: 3
	cmpl $48, %edx
	jb 6f
	movl $64, %ecx
6:	movl CX_P(%edi,%edx), %eax
	movl %eax, CX_P+12(%edi,%edx)
	addl $16, %edx
	cmpl %ecx, %edx
	jb 6b
8:	movl $2, %eax
	ret
7:	movl 4(%ebx), %eax
	cmpl 12(%ebx), %eax
	je 9b
	xorl %eax, %eax
	ret

	.section .rodata
	.balign 4
cx_rgb:	.long cx_rgb_gen, cx_rgb_mul, cx_rgb_copy, cx_rgb_lerp
cx_a:	.long cx_a_gen, cx_a_mul, cx_a_copy, cx_a_lerp
	.text

# CXGEN ch -- cc_out byte ch = clamp((A - B) * C' + D), C' = C + C>>7
	.macro CXGEN ch
	movl CX_P+\ch*16(%esi), %eax
	movzbl (%eax), %eax
	movl CX_P+\ch*16+4(%esi), %edx
	movzbl (%edx), %edx
	subl %edx, %eax
	movl CX_P+\ch*16+8(%esi), %edx
	movzbl (%edx), %edx
	movl %edx, %ecx
	shrl $7, %ecx
	addl %ecx, %edx			# 255 -> 256
	leal (%eax,%edx), %ecx
	subl %edx, %eax
	movl qsq(,%ecx,4), %ecx
	subl qsq(,%eax,4), %ecx		# (A - B) * C'
	sarl $8, %ecx
	movl CX_P+\ch*16+12(%esi), %edx
	movzbl (%edx), %edx
	addl %edx, %ecx
	movb clamp8(%ecx), %al
	movb %al, cc_out+\ch
	.endm

# CXMUL ch -- A * C' >> 8 (B = D = 0: already 0..255)
	.macro CXMUL ch
	movl CX_P+\ch*16(%esi), %eax
	movzbl (%eax), %eax
	movl CX_P+\ch*16+8(%esi), %edx
	movzbl (%edx), %edx
	movl %edx, %ecx
	shrl $7, %ecx
	addl %ecx, %edx
	leal (%eax,%edx), %ecx
	subl %edx, %eax
	movl qsq(,%ecx,4), %ecx
	subl qsq(,%eax,4), %ecx
	shrl $8, %ecx
	movb %cl, cc_out+\ch
	.endm

# CXLERP ch -- B + ((A - B) * C') >> 8 when D = B: between A and B, so no
# clamp, and B is added as a byte (the sum is in 0..255)
	.macro CXLERP ch
	movl CX_P+\ch*16+4(%esi), %edx
	movzbl (%edx), %edx
	movl CX_P+\ch*16(%esi), %eax
	movzbl (%eax), %eax
	movb %dl, cc_out+\ch
	subl %edx, %eax
	movl CX_P+\ch*16+8(%esi), %edx
	movzbl (%edx), %edx
	movl %edx, %ecx
	shrl $7, %ecx
	addl %ecx, %edx			# 255 -> 256
	leal (%eax,%edx), %ecx
	subl %edx, %eax
	movl qsq(,%ecx,4), %ecx
	subl qsq(,%eax,4), %ecx		# (A - B) * C'
	sarl $8, %ecx
	addb %cl, cc_out+\ch
	.endm

# CXCOPY ch -- the byte at the D address
	.macro CXCOPY ch
	movl CX_P+\ch*16+12(%esi), %eax
	movb (%eax), %al
	movb %al, cc_out+\ch
	.endm

# cc_run(esi=&pp_cx cycle) -- COMB for this pixel (as cc_eval; COMB is
# written after all reads, cycle 2 reads cycle 1's)
cc_run:
	jmp *CX_KR(%esi)
cx_rgb_gen:
	CXGEN 0
	CXGEN 1
	CXGEN 2
	jmp *CX_KA(%esi)
cx_rgb_mul:
	CXMUL 0
	CXMUL 1
	CXMUL 2
	jmp *CX_KA(%esi)
cx_rgb_copy:
	CXCOPY 0
	CXCOPY 1
	CXCOPY 2
	jmp *CX_KA(%esi)
cx_rgb_lerp:
	CXLERP 0
	CXLERP 1
	CXLERP 2
	jmp *CX_KA(%esi)
cx_a_lerp:
	CXLERP 3
	movl cc_out, %eax
	movl %eax, px+S_COMB*4
	ret
cx_copy3:				# R,G,B of one colour (alpha follows)
	movl CX_P+12(%esi), %eax
	movl (%eax), %eax
	movl %eax, cc_out
	jmp *CX_KA(%esi)
cx_copy4:				# one colour whole
	movl CX_P+12(%esi), %eax
	movl (%eax), %eax
	movl %eax, px+S_COMB*4
	ret
cx_a_gen:
	CXGEN 3
	movl cc_out, %eax
	movl %eax, px+S_COMB*4
	ret
cx_a_mul:
	CXMUL 3
	movl cc_out, %eax
	movl %eax, px+S_COMB*4
	ret
cx_a_copy:
	CXCOPY 3
	movl cc_out, %eax
	movl %eax, px+S_COMB*4
	ret

# ------------------------------------------------------------------ blender

# BLCH sh -- %ecx = (P.ch * a + M.ch * b) / d for the channel at bit sh
# (P in %ebx, M in %edi, m in %ebp)
	.macro BLCH sh
	movl %ebx, %eax
	.if \sh
	shrl $\sh, %eax
	.endif
	movzbl %al, %ecx
	imull bl_a, %ecx
	movl %edi, %eax
	.if \sh
	shrl $\sh, %eax
	.endif
	movzbl %al, %eax
	imull bl_b, %eax
	addl %ecx, %eax
	mull %ebp
	movl %edx, %ecx
	.endm

# blend(esi=&pp_bx cycle, eax=input colour) -> eax
#
# pp_setup prepares each cycle's blender (bx_build): the P and M colours'
# and the A byte's addresses, and the code: with B = 1 - A (the usual
# alpha and fog blends) the divisor is always 255, so per channel
# (P - M) * a by quarter squares + 255 * M, divided by 255 as
# (x + 1 + (x >> 8)) >> 8 (exact for x <= 255 * 255, as the reciprocal
# multiply was); other B take the general path.
	.set BX_CODE,	0
	.set BX_P,	4	# &colour
	.set BX_M,	8
	.set BX_A,	12	# &alpha byte
	.set BX_B,	16	# 0 1-A, 1 memory alpha, 2 one, 3 zero
	.set BX_SZ,	20
	.bss
	.balign 4
bl_in:	.space 4
bl_out:	.space 4
pp_bx:	.space 2*BX_SZ
bx_cvg:	.space BX_SZ
	.section .rodata
	.balign 4
bx_col:	.long bl_in, mem_c, blend_c, fog_c
bx_alpha: .long px+S_COMB*4+3, fog_c+3, px+S_SHADE*4+3, px+S_ZERO*4
	.text

# bx_build(esi=&P A M B, edi=&bx)
bx_build:
	movl (%esi), %eax
	movl bx_col(,%eax,4), %eax
	movl %eax, BX_P(%edi)
	movl 8(%esi), %eax
	movl bx_col(,%eax,4), %eax
	movl %eax, BX_M(%edi)
	movl 4(%esi), %eax
	movl bx_alpha(,%eax,4), %eax
	movl %eax, BX_A(%edi)
	movl 12(%esi), %eax
	movl %eax, BX_B(%edi)
	movl $bx_inv, BX_CODE(%edi)
	testl %eax, %eax
	jnz 2f
	movl BX_P(%edi), %eax		# B = 1 - A, P = M: M (with the input
	cmpl BX_M(%edi), %eax		# alpha), exactly as bx_inv gives it
	jne 1f
	movl $bx_m, BX_CODE(%edi)
	jmp 1f
2:
	movl $bx_p, BX_CODE(%edi)	# B = 0: d = a, P (whole when a = 0)
	cmpl $3, %eax
	je 1f
	movl $bx_gen, BX_CODE(%edi)
	cmpl $2, %eax
	jne 1f
	cmpl $3, 4(%esi)
	jne 1f
	movl $bx_m, BX_CODE(%edi)	# A = 0, B = 1: M * 255 / 255
1:	ret

bx_m:					# M, input alpha
	movl BX_M(%esi), %eax
	movl (%eax), %eax
	andl $0x00FFFFFF, %eax
	movl bl_in, %edx
	andl $0xFF000000, %edx
	orl %edx, %eax
	ret
bx_p:					# a = 0: P whole, else P, input alpha
	movl BX_P(%esi), %eax
	movl (%eax), %eax
	movl BX_A(%esi), %ecx
	cmpb $0, (%ecx)
	je 1f
	andl $0x00FFFFFF, %eax
	movl bl_in, %edx
	andl $0xFF000000, %edx
	orl %edx, %eax
1:	ret

blend:
	movl %eax, bl_in
	jmp *BX_CODE(%esi)

# BXCH ch -- bl_out byte ch = ((P - M) * a + 255 * M) / 255 (P %ebx, M %edi,
# a %ecx)
	.macro BXCH ch
	movzbl \ch(%ebx), %eax
	movzbl \ch(%edi), %edx
	subl %edx, %eax
	leal (%eax,%ecx), %ebp
	subl %ecx, %eax
	movl qsq(,%ebp,4), %ebp
	subl qsq(,%eax,4), %ebp
	movl %edx, %eax
	shll $8, %eax
	subl %edx, %eax
	addl %eax, %ebp
	movl %ebp, %eax
	shrl $8, %eax
	leal 1(%ebp,%eax), %eax
	shrl $8, %eax
	movb %al, bl_out+\ch
	.endm

bx_inv:
	pushl %ebx
	pushl %edi
	pushl %ebp
	movl BX_P(%esi), %ebx
	movl BX_M(%esi), %edi
	movl BX_A(%esi), %ecx
	movzbl (%ecx), %ecx
	testl %ecx, %ecx		# a = 0: M; a = 255: P (exactly)
	jz .Lbx_m
	cmpl $255, %ecx
	je .Lbx_p
	BXCH 0
	BXCH 1
	BXCH 2
	movb bl_in+3, %al		# alpha passes through
	movb %al, bl_out+3
	movl bl_out, %eax
	popl %ebp
	popl %edi
	popl %ebx
	ret
.Lbx_p:
	movl %ebx, %edi
.Lbx_m:
	movl (%edi), %eax
	andl $0x00FFFFFF, %eax
	movl bl_in, %edx
	andl $0xFF000000, %edx
	orl %edx, %eax
	popl %ebp
	popl %edi
	popl %ebx
	ret

bx_gen:
	pushl %ebx
	pushl %edi
	movl BX_P(%esi), %ebx
	movl (%ebx), %ebx
	movl BX_M(%esi), %edi
	movl (%edi), %edi
	movl BX_A(%esi), %ecx
	movzbl (%ecx), %ecx
	movl BX_B(%esi), %eax		# B
	testl %eax, %eax
	jne 5f
	movl $255, %edx
	subl %ecx, %edx
	jmp 8f
5:	cmpl $1, %eax
	jne 6f
	movzbl mem_c+3, %edx
	jmp 8f
6:	cmpl $2, %eax
	jne 7f
	movl $255, %edx
	jmp 8f
7:	xorl %edx, %edx
8:	leal (%ecx,%edx), %eax		# d = a + b
	cmpl $1, %eax
	jbe 20f
	pushl %esi
	pushl %ebp
	movl %ecx, bl_a
	movl %edx, bl_b
	movl bl_recip(,%eax,4), %ebp	# (x * m) >> 32 = x / d exactly
	BLCH 16				# channels 2, 1, 0 into %esi
	movl %ecx, %esi
	BLCH 8
	shll $8, %esi
	orl %ecx, %esi
	BLCH 0
	shll $8, %esi
	orl %ecx, %esi
	movl bl_in, %eax		# alpha passes through
	andl $0xFF000000, %eax
	orl %esi, %eax
	popl %ebp
	popl %esi
	jmp .Lbldone
20:	movl %ebx, %eax			# d = 0: P whole
	jb .Lbldone
	testl %ecx, %ecx		# d = 1: P (a = 1) or M (b = 1), input alpha
	jnz 21f
	movl %edi, %eax
21:	andl $0x00FFFFFF, %eax
	movl bl_in, %ecx
	andl $0xFF000000, %ecx
	orl %ecx, %eax
.Lbldone:
	popl %edi
	popl %ebx
	ret

# bl_recip_init -- bl_recip[d] = floor(2^32 / d) + 1, d = 2..510
bl_recip_init:
	movl $2, %ecx
1:	movl $1, %edx
	xorl %eax, %eax
	divl %ecx
	incl %eax
	movl %eax, bl_recip(,%ecx,4)
	incl %ecx
	cmpl $511, %ecx
	jb 1b
	ret
	.bss
bl_a:		.space 4
bl_b:		.space 4
bl_recip:	.space 511*4
	.text


# ------------------------------------------------------------------ framebuffer

# The colour image's pixel size picks these per pp_setup (rc_cimg dirties
# it): pp_fbr / pp_fbw.

# fb_read16 / fb_read32() -> eax = colour at pix_addr (R,G,B,A)
fb_read16:
	movl pix_addr, %eax
	xorl $2, %eax
	andl $RDRAM_MASK, %eax
	movzwl rdram(%eax), %eax
	movl rgba16_lut(,%eax,4), %eax
	ret
fb_read32:
	movl pix_addr, %eax
	andl $RDRAM_MASK & ~3, %eax
	movl rdram(%eax), %eax		# R<<24|G<<16|B<<8|A
	bswapl %eax
	ret

# fb_write16 / fb_write32(eax=R,G,B,A)
fb_write16:				# RGBA5551, coverage bit set
	.ifdef DEBUG
	incl st_px
	.endif
	andl $0x00F8F8F8, %eax		# the top five bits of R, G, B
	movl %eax, %edx
	shll $8, %edx			# R: 7:3 -> 15:11
	andl $0xF800, %edx
	movl %eax, %ecx
	shrl $5, %ecx			# G: 15:11 -> 10:6
	andl $0x07C0, %ecx
	orl %ecx, %edx
	shrl $18, %eax			# B: 23:19 -> 5:1
	orl %eax, %edx
	orl $1, %edx
	movl pix_addr, %eax
	xorl $2, %eax
	andl $RDRAM_MASK, %eax
	movw %dx, rdram(%eax)
	ret
fb_write32:
	.ifdef DEBUG
	incl st_px
	.endif
	bswapl %eax
	movl pix_addr, %edx
	andl $RDRAM_MASK & ~3, %edx
	movl %eax, rdram(%edx)
	ret

# ------------------------------------------------------------------ pixel

# pp_pixel -- run one pixel through the pipeline (inputs pix_*, SHADE slot)
	.globl pp_pixel
pp_pixel:
	cmpl $0, pp_zcmp
	je 1f
	.ifdef DEBUG
	testl $GFXDBG_NOZ, gfx_dbg_flags
	jnz 1f
	.endif
	movl pp_zsrc, %eax		# pixel's or primitive's depth
	movl (%eax), %eax
	movl pix_zi, %ecx
	movzwl zbuf(,%ecx,2), %edx
	addl pp_zbias, %edx		# decal: DECAL_BIAS
	cmpl %edx, %eax
	ja .Lreject
1:	pushl %esi
	cmpl $0, pp_smp0
	je 4f
	movl $tp0, %esi
	movl pix_s, %eax
	movl pix_t, %edx
	call ts_run
	movl %eax, px+S_T0*4
4:	cmpl $0, pp_smp1
	je 5f
	movl $tp1, %esi
	movl pix_s, %eax
	movl pix_t, %edx
	call ts_run
	movl %eax, px+S_T1*4
5:	movl $pp_cx, %esi
	call cc_run
	cmpl $0, pp_two
	je 6f
	movl $pp_cx+CX_SZ, %esi
	call cc_run
6:	cmpl $0, pp_astg		# alpha compare / alpha as coverage
	jne .Lpp_alpha
8:	cmpl $0, pp_memrd
	je 9f
	call *pp_fbr
	movl %eax, mem_c
9:	movl px+S_COMB*4, %eax		# blender
	.ifdef DEBUG
	testl $GFXDBG_NOBLEND, gfx_dbg_flags
	jnz 11f
	.endif
	cmpl $0, pp_nbl			# 2-cycle: first blend always (fog);
	je 11f				# the last with FORCE_BL
	movl $pp_bx, %esi
	call blend
	cmpl $2, pp_nbl
	jne 11f
	movl $pp_bx+BX_SZ, %esi
	call blend
11:	cmpl $0, pp_cvgmix
	jne .Lpp_cvg
13:	popl %esi
	call *pp_fbw
	cmpl $0, pp_zupd
	je .Lreject
	movl pp_zsrc, %eax
	movl (%eax), %eax
	movl pix_zi, %ecx
	movw %ax, zbuf(,%ecx,2)
.Lreject:
	ret
.Lreject_esi:
	popl %esi
	ret
.Lpp_cvg:
	movl $0, pp_cvgmix
	movl $bx_cvg, %esi		# IN * a + MEM * (1 - a)
	call blend
	jmp 13b
.Lpp_alpha:
	movzbl px+S_COMB*4+3, %eax
	cmpl $0, pp_acmp
	je 7f
	movzbl blend_c+3, %edx
	cmpl %edx, %eax
	jb .Lreject_esi
	testl %eax, %eax
	jz .Lreject_esi
7:
	.ifdef DEBUG
	testl $GFXDBG_NOCVG, gfx_dbg_flags
	jnz 8b
	.endif
	cmpl $0, pp_cvgsel		# alpha-derived coverage without FORCE_BL:
	je 8b				# no coverage -> nothing written, partial
	cmpl $0, pp_force		# coverage -> edge blend with memory
	jne 8b
	cmpl $8, %eax
	jb .Lreject_esi
	cmpl $248, %eax
	jae 8b
	movl $1, pp_cvgmix
	call *pp_fbr
	movl %eax, mem_c
	jmp 8b

# PIX_NEXT -- pix_addr / pix_zi to the next pixel on the row
	.macro PIX_NEXT
	movl pix_step, %eax
	addl %eax, pix_addr
	incl pix_zi
	.endm

# pix_at(eax=x, edx=y) -- set pix_addr / pix_zi
pix_at:
	pushl %eax
	imull cimg_w, %edx
	addl %edx, %eax
	movl %eax, pix_zi
	movl cimg_size, %ecx
	decl %ecx			# 16 bpp: *2, 32 bpp: *4
	shll %cl, %eax
	addl cimg_addr, %eax
	movl %eax, pix_addr
	movl $1, %eax
	shll %cl, %eax
	movl %eax, pix_step
	popl %eax
	ret

# clip_rect(eax=x0, edx=y0, ecx=x1, [esp+4]=y1) clamps against the scissor
# and the 640x480 depth buffer; results in rc_x0 rc_y0 rc_x1 rc_y1
	.bss
rc_x0:	.space 4
rc_y0:	.space 4
rc_x1:	.space 4
rc_y1:	.space 4
	.text
clip_rect:
	cmpl sc_x0, %eax
	jge 1f
	movl sc_x0, %eax
1:	movl %eax, rc_x0
	cmpl sc_y0, %edx
	jge 2f
	movl sc_y0, %edx
2:	movl %edx, rc_y0
	cmpl sc_x1, %ecx
	jle 3f
	movl sc_x1, %ecx
3:	cmpl cimg_w, %ecx
	jle 4f
	movl cimg_w, %ecx
4:	movl %ecx, rc_x1
	movl 4(%esp), %eax
	cmpl sc_y1, %eax
	jle 5f
	movl sc_y1, %eax
5:	cmpl $480, %eax
	jle 6f
	movl $480, %eax
6:	movl %eax, rc_y1
	ret

# ------------------------------------------------------------------ rectangles

# raster_fillrect([esp+4]=uly, +8 ulx, +12 lry, +16 lrx) in pixels
	.globl raster_fillrect
raster_fillrect:
	cmpl $0, ras_skip_n		# frame skipping: this task drawn?
	je 0f
	call ras_mark
	jc ras_none
0:
	.ifdef DEBUG
	incl st_fill
	.endif
	pushl %ebx
	pushl %esi
	pushl %edi
	pushl %ebp
	cmpl $0, pp_dirty
	je 0f
	call pp_setup
0:	movl 20(%esp), %edx		# uly
	movl 24(%esp), %eax		# ulx
	movl 32(%esp), %ecx		# lrx
	movl 28(%esp), %ebx		# lry
	cmpl $2, pp_cycle		# copy/fill: lower-right inclusive
	jb 1f
	incl %ecx
	incl %ebx
1:	pushl %ebx
	call clip_rect
	addl $4, %esp
	cmpl $3, pp_cycle
	jne .Lfr_shaded
	movl cimg_addr, %eax		# filling the depth image: clear ours too
	cmpl zimg_addr, %eax
	jne 2f
	call clear_zrect
2:	movl fill_color, %esi		# 16 bpp: even x takes the high half
	movl %esi, %edi
	shrl $16, %edi
	movl %esi, %eax			# fr_x = hi ^ lo (odd x: masked in)
	xorl %edi, %eax
	movl %eax, fr_x
	movl rc_y0, %ebp
3:	cmpl rc_y1, %ebp
	jge 9f
	movl rc_x0, %ebx
	cmpl rc_x1, %ebx
	jge 8f
	movl %ebx, %eax
	movl %ebp, %edx
	call pix_at
	movl pix_addr, %edx
	cmpl $3, cimg_size
	je 6f
	testl $2, %edx			# 16 bpp: a pixel to a word boundary,
	jz 5f				# then whole words, then the last pixel
	call fr_pix
	cmpl rc_x1, %ebx
	jge 8f
5:	movl rc_x1, %ecx		# words: two pixels each
	subl %ebx, %ecx
	shrl $1, %ecx
	jz 4f
	movl %edx, %eax
	andl $RDRAM_MASK, %eax
	leal (%eax,%ecx,4), %eax
	cmpl $RDRAM_MASK + 1, %eax	# (not across the end of RDRAM)
	ja 4f
	pushl %edi
	leal (%ebx,%ecx,2), %eax
	pushl %eax
	movl %edx, %edi
	andl $RDRAM_MASK, %edi
	addl $rdram, %edi
	leal (%edx,%ecx,4), %edx
	movl %esi, %eax			# even x: the high half first
	testl $1, %ebx
	jz 7f
	roll $16, %eax
7:	rep stosl
	popl %ebx
	popl %edi
4:	cmpl rc_x1, %ebx
	jge 8f
	call fr_pix
	jmp 4b
6:	movl %edx, %eax
	andl $RDRAM_MASK & ~3, %eax
	movl %esi, rdram(%eax)
	addl $4, %edx
	incl %ebx
	cmpl rc_x1, %ebx
	jl 6b
8:	incl %ebp
	jmp 3b
9:	popl %ebp
	popl %edi
	popl %esi
	popl %ebx
	ret
# fr_pix -- one 16-bit fill pixel at edx (guest), x = ebx; both advance
fr_pix:
	movl %edx, %eax
	xorl $2, %eax
	andl $RDRAM_MASK, %eax
	movl %ebx, %ecx			# hi ^ ((hi ^ lo) & -(x & 1))
	andl $1, %ecx
	negl %ecx
	andl fr_x, %ecx
	xorl %edi, %ecx
	movw %cx, rdram(%eax)
	addl $2, %edx
	incl %ebx
	ret
.Lfr_shaded:				# 1/2-cycle fill: full pipeline, no shade
	movl $0, px+S_SHADE*4
	movl $0, pix_s
	movl $0, pix_t
	movl prim_z, %eax
	movl %eax, pix_z
	call tp_prep_all
	call fr_fast			# a whole rectangle of one colour?
	testl %eax, %eax
	jnz 9b
	movl rc_y0, %ebp
1:	cmpl rc_y1, %ebp
	jge 9b
	movl rc_x0, %ebx
	movl %ebx, %eax
	movl %ebp, %edx
	call pix_at
2:	cmpl rc_x1, %ebx
	jge 3f
	call pp_pixel
	PIX_NEXT
	incl %ebx
	jmp 2b
3:	incl %ebp
	jmp 1b

# fr_fast -- a 1-cycle shaded fill rectangle into a 16-bit image without
# depth, alpha compare or coverage: every pixel's inputs are the same
# (shade 0, s = t = 0, constants), and the combiner reads no COMBINED, so
# COMB is computed once (pp_comb).  Without blending the rectangle is one
# RGBA5551 value; with a 1-A blend of a constant P and alpha with memory
# each output channel depends on the memory's 5-bit channel only: three
# 32-entry tables of the blended, packed channel, so a pixel is a read,
# three lookups and a write.  -> eax = 1 drawn, 0 not handled.
	.bss
	.balign 4
ff_tab:		.space 3*32*4		# R << 11, G << 6, B << 1 per 5-bit M
ff_p:		.space 4
ff_a:		.space 4
	.text
fr_fast:
	.ifdef DEBUG
	cmpl $0, gfx_dbg_flags
	jne .Lff_no
	.endif
	cmpl $2, cimg_size
	jne .Lff_no
	cmpl $0, pp_two
	jne .Lff_no
	movl pp_zcmp, %eax
	orl pp_zupd, %eax
	orl pp_astg, %eax
	jnz .Lff_no
	btl $S_COMB, pp_cxuse		# (the previous pixel's)
	jc .Lff_no
	cmpl $0, pp_nbl
	je .Lff_const
	cmpl $bx_inv, pp_bx+BX_CODE
	jne .Lff_no
	cmpl $mem_c, pp_bx+BX_M
	jne .Lff_no
	cmpl $mem_c, pp_bx+BX_P
	je .Lff_no
	pushl %ebx
	pushl %esi
	pushl %edi
	pushl %ebp
	call pp_comb
	movl pp_bx+BX_P, %eax		# P: IN is COMB
	cmpl $bl_in, %eax
	jne 1f
	movl $px+S_COMB*4, %eax
1:	movl (%eax), %eax
	movl %eax, ff_p
	movl pp_bx+BX_A, %eax
	movzbl (%eax), %eax
	movl %eax, ff_a
	xorl %edi, %edi			# tables: channel edi, 5-bit m in ebx
2:	xorl %ebx, %ebx
3:	movl %ebx, %eax			# m = m5 << 3 | m5 >> 2
	shll $3, %eax
	movl %ebx, %edx
	shrl $2, %edx
	orl %edx, %eax
	movzbl ff_p(%edi), %ecx		# x = (P - m) * a + 255 * m
	subl %eax, %ecx
	imull ff_a, %ecx
	movl %eax, %edx
	shll $8, %edx
	subl %eax, %edx
	addl %edx, %ecx
	movl %ecx, %eax			# x / 255, as bx_inv
	shrl $8, %eax
	leal 1(%ecx,%eax), %eax
	shrl $8, %eax
	shrl $3, %eax			# packed as fb_write16
	movb ff_sh(%edi), %cl
	shll %cl, %eax
	movl %edi, %edx
	shll $5, %edx
	addl %ebx, %edx
	movl %eax, ff_tab(,%edx,4)
	incl %ebx
	cmpl $32, %ebx
	jb 3b
	incl %edi
	cmpl $3, %edi
	jb 2b
	movl rc_y0, %ebp
4:	cmpl rc_y1, %ebp
	jge 8f
	movl rc_x1, %edi
	movl rc_x0, %eax
	subl %eax, %edi
	jle 7f
	movl %ebp, %edx
	call pix_at
	movl pix_addr, %edx
5:	movl %edx, %eax
	xorl $2, %eax
	andl $RDRAM_MASK, %eax
	movzwl rdram(%eax), %ecx
	movl %ecx, %ebx			# R
	shrl $11, %ebx
	movl ff_tab(,%ebx,4), %esi
	movl %ecx, %ebx			# G
	shrl $6, %ebx
	andl $31, %ebx
	orl ff_tab+32*4(,%ebx,4), %esi
	shrl $1, %ecx			# B
	andl $31, %ecx
	orl ff_tab+64*4(,%ecx,4), %esi
	orl $1, %esi
	movw %si, rdram(%eax)
	.ifdef DEBUG
	incl st_px
	.endif
	addl $2, %edx
	decl %edi
	jnz 5b
7:	incl %ebp
	jmp 4b
8:	popl %ebp
	popl %edi
	popl %esi
	popl %ebx
	movl $1, %eax
	ret
.Lff_const:				# no blend: COMB packed, everywhere
	pushl %ebx
	pushl %esi
	pushl %edi
	pushl %ebp
	call pp_comb
	movl px+S_COMB*4, %eax		# as fb_write16
	andl $0x00F8F8F8, %eax
	movl %eax, %esi
	shll $8, %esi
	andl $0xF800, %esi
	movl %eax, %ecx
	shrl $5, %ecx
	andl $0x07C0, %ecx
	orl %ecx, %esi
	shrl $18, %eax
	orl %eax, %esi
	orl $1, %esi
	movl rc_y0, %ebp
4:	cmpl rc_y1, %ebp
	jge 8b
	movl rc_x1, %edi
	movl rc_x0, %eax
	subl %eax, %edi
	jle 7f
	movl %ebp, %edx
	call pix_at
	movl pix_addr, %edx
5:	movl %edx, %eax
	xorl $2, %eax
	andl $RDRAM_MASK, %eax
	movw %si, rdram(%eax)
	.ifdef DEBUG
	incl st_px
	.endif
	addl $2, %edx
	decl %edi
	jnz 5b
7:	incl %ebp
	jmp 4b
.Lff_no:
	xorl %eax, %eax
	ret

	.section .rodata
ff_sh:	.byte 11, 6, 1
	.text

# pp_comb -- texels and the (1-cycle) combiner for pixel inputs pix_*
pp_comb:
	pushl %esi
	cmpl $0, pp_smp0
	je 1f
	movl $tp0, %esi
	movl pix_s, %eax
	movl pix_t, %edx
	call ts_run
	movl %eax, px+S_T0*4
1:	cmpl $0, pp_smp1
	je 2f
	movl $tp1, %esi
	movl pix_s, %eax
	movl pix_t, %edx
	call ts_run
	movl %eax, px+S_T1*4
2:	movl $pp_cx, %esi
	call cc_run
	popl %esi
	ret

clear_zrect:				# (deferred: zc_flush)
	cmpl $0, zc_on
	je 1f
	movl rc_x0, %eax		# another rectangle pending: that one first
	cmpl zc_x0, %eax
	jne 2f
	movl rc_y0, %eax
	cmpl zc_y0, %eax
	jne 2f
	movl rc_x1, %eax
	cmpl zc_x1, %eax
	jne 2f
	movl rc_y1, %eax
	cmpl zc_y1, %eax
	jne 2f
	movl cimg_w, %eax
	cmpl zc_w, %eax
	je 9f
2:	call zc_flush
1:	movl rc_x0, %eax
	movl %eax, zc_x0
	movl rc_y0, %eax
	movl %eax, zc_y0
	movl rc_x1, %eax
	movl %eax, zc_x1
	movl rc_y1, %eax
	movl %eax, zc_y1
	movl cimg_w, %eax
	movl %eax, zc_w
	movl $1, zc_on
	movl $1, pp_dirty		# (pp_setup flushes it for depth users)
9:	ret

# The depth image's fill clears our depth buffer too, but only when a
# primitive that reads or writes depth comes (pp_setup): screens that fill
# the depth image every frame and never use it skip the clear.
	.bss
	.balign 4
zc_on:	.space 4			# a clear is pending
zc_x0:	.space 4
zc_y0:	.space 4
zc_x1:	.space 4
zc_y1:	.space 4
zc_w:	.space 4			# its image width
	.text
	.globl zc_flush
zc_flush:				# one multiply per row, words
	cmpl $0, zc_on
	je 9f
	movl $0, zc_on
	pushl %edi
	pushl %ebp
	movl zc_y0, %ebp
1:	cmpl zc_y1, %ebp
	jge 3f
	movl zc_x1, %ecx
	subl zc_x0, %ecx
	jle 4f
	movl %ebp, %eax
	imull zc_w, %eax
	addl zc_x0, %eax
	leal zbuf(,%eax,2), %edi
	movl $0xFFFFFFFF, %eax
	testl $2, %edi			# to a 32-bit boundary
	jz 5f
	stosw
	decl %ecx
5:	movl %ecx, %edx
	shrl $1, %ecx
	rep stosl
	testl $1, %edx
	jz 4f
	stosw
4:	incl %ebp
	jmp 1b
3:	popl %ebp
	popl %edi
9:	ret

# raster_texrect([esp+4]=uly, ulx, lry, lrx (10.2), tile, flip)
	.bss
tr_s:	.space 4			# 16.16 at the rectangle's first pixel
tr_t:	.space 4
tr_ds:	.space 4
tr_dt:	.space 4
tr_x0:	.space 4			# unclipped origin, pixels
tr_y0:	.space 4
tr_flip: .space 4
tr_sx:	.space 4			# s, t step per pixel along x
tr_tx:	.space 4
	.text
	.globl raster_texrect
raster_texrect:
	cmpl $0, ras_skip_n		# frame skipping: this task drawn?
	je 0f
	call ras_mark
	jc ras_none
0:
	.ifdef DEBUG
	incl st_rect
	.endif
	pushl %ebx
	pushl %esi
	pushl %edi
	pushl %ebp
	movl 36(%esp), %eax		# tile
	cmpl pp_tile, %eax
	je 0f
	movl %eax, pp_tile
	movl $1, pp_dirty
0:	cmpl $0, pp_dirty
	je 0f
	call pp_setup
0:	movl 40(%esp), %eax
	movl %eax, tr_flip
	movl rdp_half1, %eax		# s, t: s10.5 -> 16.16
	movl %eax, %edx
	sarl $16, %eax
	shll $11, %eax
	movl %eax, tr_s
	movswl %dx, %edx
	shll $11, %edx
	movl %edx, tr_t
	movl rdp_half2, %eax		# dsdx, dtdy: s5.10 -> 16.16
	movl %eax, %edx
	sarl $16, %eax
	shll $6, %eax
	movswl %dx, %edx
	shll $6, %edx
	cmpl $2, pp_cycle		# copy mode moves 4 texels per step
	jne 1f
	sarl $2, %eax
1:	movl %eax, tr_ds
	movl %edx, tr_dt
	movl 24(%esp), %eax		# ulx
	shrl $2, %eax
	movl %eax, tr_x0
	movl 20(%esp), %edx		# uly
	shrl $2, %edx
	movl %edx, tr_y0
	movl 32(%esp), %ecx		# lrx
	shrl $2, %ecx
	movl 28(%esp), %ebx		# lry
	shrl $2, %ebx
	cmpl $2, pp_cycle
	jb 2f
	incl %ecx
	incl %ebx
2:	pushl %ebx
	call clip_rect
	addl $4, %esp
	movl $0, px+S_SHADE*4
	movl prim_z, %eax
	movl %eax, pix_z
	call tp_prep_all
	movl rc_y0, %ebp
	movl tr_ds, %eax		# s / t steps along x
	xorl %edx, %edx
	cmpl $0, tr_flip
	je 1f
	movl tr_dt, %edx
	xorl %eax, %eax
1:	movl %eax, tr_sx
	movl %edx, tr_tx
	call tf_check
	cmpl $2, pp_cycle
	jne .Ltr_row
	movl pp_t0, %ecx		# copy mode: TEXEL0's tile, no combiner
	movl $tp0, %edi
	call tp_prep
.Ltr_row:
	cmpl rc_y1, %ebp
	jge .Ltr_done
	movl rc_x1, %edi		# pixels in the row
	movl rc_x0, %eax
	subl %eax, %edi
	jle .Ltr_next
	movl %ebp, %edx
	call pix_at
	movl rc_x0, %eax		# along x / along y offsets
	subl tr_x0, %eax
	movl %ebp, %edx
	subl tr_y0, %edx
	cmpl $0, tr_flip
	je 3f
	xchgl %eax, %edx
3:	imull tr_ds, %eax
	addl tr_s, %eax
	movl %eax, pix_s
	imull tr_dt, %edx
	addl tr_t, %edx
	movl %edx, pix_t
	cmpl $2, pp_cycle
	je .Ltr_copy
	cmpl $1, tf_on
	je .Ltr_fast
	ja .Ltr_fast2
.Ltr_pix:
	call pp_pixel
	PIX_NEXT
	movl tr_sx, %eax
	addl %eax, pix_s
	movl tr_tx, %eax
	addl %eax, pix_t
	decl %edi
	jnz .Ltr_pix
.Ltr_next:
	incl %ebp
	jmp .Ltr_row
.Ltr_copy:				# copy: texel straight to memory
	movl $tp0, %esi
	cmpl $fb_write16, pp_fbw	# RGBA5551 texels into a 16-bit image:
	jne 1f				# the texel with the coverage bit set
	cmpl $0, TP_RAW(%esi)		# (no expansion and packing)
	jne .Ltr_raw
1:	movl pix_s, %eax
	sarl $16, %eax
	movl pix_t, %edx
	sarl $16, %edx
	call ts_texel
	cmpl $0, pp_acmp
	je 5f
	testl $0xFF000000, %eax
	jz 6f
5:	call *pp_fbw
6:	PIX_NEXT
	movl tr_sx, %eax
	addl %eax, pix_s
	movl tr_tx, %eax
	addl %eax, pix_t
	decl %edi
	jnz 1b
	jmp .Ltr_next
.Ltr_raw:
	movl pix_s, %eax
	sarl $16, %eax
	movl pix_t, %edx
	sarl $16, %edx
	call ts_texel_raw
	cmpl $0, pp_acmp		# alpha compare: the alpha bit
	je 5f
	testl $1, %eax
	jz 6f
5:	orl $1, %eax
	.ifdef DEBUG
	incl st_px
	.endif
	movl pix_addr, %edx
	xorl $2, %edx
	andl $RDRAM_MASK, %edx
	movw %ax, rdram(%edx)
6:	PIX_NEXT
	movl tr_sx, %eax
	addl %eax, pix_s
	movl tr_tx, %eax
	addl %eax, pix_t
	decl %edi
	jnz .Ltr_raw
	jmp .Ltr_next
# TFCW -- write pal16 entry %eax (alpha compare against tf_thr24) at %ebp
	.macro TFCW
	cmpl tf_thr24, %eax
	jb .Ltfcw\@
	.ifdef DEBUG
	incl st_px
	.endif
	movl %ebp, %edx
	xorl $2, %edx
	andl $RDRAM_MASK, %edx
	movw %ax, rdram(%edx)
.Ltfcw\@:
	.endm
# TFC8 / TFC4 -- TFA for CI texels without a wrap: the packed palette
	.macro TFC8
.Ltfc8\@:
	movl %ebx, %eax
	sarl $16, %eax
	xorl tf_xs, %eax
	addl tf_row, %eax
	andl $0xFFF, %eax
	movzbl tmem(%eax), %ecx
	movl pal16(,%ecx,4), %eax
	movl %ecx, tf_lidx
	TFCW
	addl $2, %ebp
	addl tr_sx, %ebx
	decl %edi
	jnz .Ltfc8\@
	.endm
# TFC8P -- TFC8 when s steps one texel per pixel: pixel pairs on word
# boundaries of the image are one 32-bit store (the first pixel in the high
# half, as RDRAM keeps a guest word)
	.macro TFC8P
	testl $2, %ebp			# to a word boundary
	jz .Ltfp1\@
	pushl %edi
	movl $1, %edi
	TFC8
	popl %edi
	decl %edi
	jz .Ltfpe\@
.Ltfp1\@:
	cmpl $2, %edi
	jb .Ltfpt\@
.Ltfpl\@:
	movl %ebx, %eax
	sarl $16, %eax
	leal 1(%eax), %edx
	xorl tf_xs, %eax
	xorl tf_xs, %edx
	addl tf_row, %eax
	addl tf_row, %edx
	andl $0xFFF, %eax
	andl $0xFFF, %edx
	movzbl tmem(%eax), %eax
	movzbl tmem(%edx), %edx
	movl %edx, tf_lidx
	movl pal16(,%eax,4), %eax
	movl pal16(,%edx,4), %edx
	movl tf_thr24, %ecx
	cmpl %ecx, %eax
	jb .Ltfps\@
	cmpl %ecx, %edx
	jb .Ltfps\@
	.ifdef DEBUG
	addl $2, st_px
	.endif
	shll $16, %eax
	movw %dx, %ax
	movl %ebp, %ecx
	andl $RDRAM_MASK, %ecx
	movl %eax, rdram(%ecx)
.Ltfpn\@:
	addl $4, %ebp
	addl $0x20000, %ebx
	subl $2, %edi
	cmpl $2, %edi
	jae .Ltfpl\@
.Ltfpt\@:
	testl %edi, %edi		# the last pixel
	jz .Ltfpe\@
	TFC8
	jmp .Ltfpe\@
.Ltfps\@:				# a pair with a pixel the compare drops
	cmpl %ecx, %eax
	jb 1f
	.ifdef DEBUG
	incl st_px
	.endif
	movl %ebp, %ecx
	xorl $2, %ecx
	andl $RDRAM_MASK, %ecx
	movw %ax, rdram(%ecx)
	movl tf_thr24, %ecx
1:	cmpl %ecx, %edx
	jb .Ltfpn\@
	.ifdef DEBUG
	incl st_px
	.endif
	movl %ebp, %ecx
	addl $2, %ecx
	xorl $2, %ecx
	andl $RDRAM_MASK, %ecx
	movw %dx, rdram(%ecx)
	jmp .Ltfpn\@
.Ltfpe\@:
	.endm

# TFC4P -- TFC4 when s steps one texel per pixel and a pixel pair (an
# image word) is a texel pair (one TMEM byte: the first texel in the high
# nibble)
	.macro TFC4P
	testl $2, %ebp			# to a word boundary
	jz .Ltf4a\@
	pushl %edi
	movl $1, %edi
	TFC4
	popl %edi
	decl %edi
	jz .Ltf4e\@
.Ltf4a\@:
	cmpl $2, %edi
	jb .Ltf4t\@
.Ltf4l\@:
	movl %ebx, %eax
	sarl $16, %eax
	xorl tf_xs, %eax
	shrl $1, %eax
	addl tf_row, %eax
	andl $0xFFF, %eax
	movzbl tmem(%eax), %eax
	movl %eax, %edx
	shrl $4, %eax
	andl $15, %edx
	orl tf_pal, %eax
	orl tf_pal, %edx
	movl %edx, tf_lidx
	movl pal16(,%eax,4), %eax
	movl pal16(,%edx,4), %edx
	TFPAIRW
	addl $4, %ebp
	addl $0x20000, %ebx
	subl $2, %edi
	cmpl $2, %edi
	jae .Ltf4l\@
.Ltf4t\@:
	testl %edi, %edi		# the last pixel
	jz .Ltf4e\@
	TFC4
.Ltf4e\@:
	.endm

# TFPAIRW -- packed entries eax (first pixel), edx to the image word at ebp
# with the alpha compare per pixel (ecx clobbered)
	.macro TFPAIRW
	movl tf_thr24, %ecx
	cmpl %ecx, %eax
	jb .Ltpw1\@
	cmpl %ecx, %edx
	jb .Ltpw1\@
	.ifdef DEBUG
	addl $2, st_px
	.endif
	shll $16, %eax
	movw %dx, %ax
	movl %ebp, %ecx
	andl $RDRAM_MASK, %ecx
	movl %eax, rdram(%ecx)
	jmp .Ltpwe\@
.Ltpw1\@:
	cmpl %ecx, %eax
	jb .Ltpw2\@
	.ifdef DEBUG
	incl st_px
	.endif
	movl %ebp, %ecx
	xorl $2, %ecx
	andl $RDRAM_MASK, %ecx
	movw %ax, rdram(%ecx)
	movl tf_thr24, %ecx
.Ltpw2\@:
	cmpl %ecx, %edx
	jb .Ltpwe\@
	.ifdef DEBUG
	incl st_px
	.endif
	movl %ebp, %ecx
	addl $2, %ecx
	xorl $2, %ecx
	andl $RDRAM_MASK, %ecx
	movw %dx, rdram(%ecx)
.Ltpwe\@:
	.endm

# TFQPAIR off -- the indices in al, ah to the image word at ebp + off (the
# alpha compare per pixel; esi, edx, ecx clobbered)
	.macro TFQPAIR off
	movzbl %al, %ecx
	movl pal16(,%ecx,4), %edx
	movzbl %ah, %ecx
	movl %ecx, tf_lidx
	movl pal16(,%ecx,4), %esi
	movl tf_thr24, %ecx
	cmpl %ecx, %edx
	jb .Ltqs\@
	cmpl %ecx, %esi
	jb .Ltqs\@
	.ifdef DEBUG
	addl $2, st_px
	.endif
	shll $16, %edx
	movw %si, %dx
	leal \off(%ebp), %ecx
	andl $RDRAM_MASK, %ecx
	movl %edx, rdram(%ecx)
	jmp .Ltqe\@
.Ltqs\@:
	cmpl %ecx, %edx			# one by one
	jb 1f
	.ifdef DEBUG
	incl st_px
	.endif
	leal \off(%ebp), %ecx
	xorl $2, %ecx
	andl $RDRAM_MASK, %ecx
	movw %dx, rdram(%ecx)
	movl tf_thr24, %ecx
1:	cmpl %ecx, %esi
	jb .Ltqe\@
	.ifdef DEBUG
	incl st_px
	.endif
	leal \off+2(%ebp), %ecx
	xorl $2, %ecx
	andl $RDRAM_MASK, %ecx
	movw %si, rdram(%ecx)
.Ltqe\@:
	.endm

# TFC8Q -- TFC8P four texels at a time (tfq_ok: texel quads aligned with
# pixel pairs, no TMEM wrap in the row): a TMEM word is four indices
	.macro TFC8Q
.Ltfqh\@:
	testl $0x30000, %ebx		# to a texel quad
	jz .Ltfqa\@
	pushl %edi
	movl $1, %edi
	TFC8
	popl %edi
	decl %edi
	jmp .Ltfqh\@
.Ltfqa\@:
	cmpl $4, %edi
	jb .Ltfqt\@
	movl %ebx, %eax
	andl $0xFFFF, %eax
	movl %eax, tf_frac
	sarl $16, %ebx			# whole texels
.Ltfql\@:
	movl %ebx, %ecx
	xorl tf_xs, %ecx
	addl tf_row, %ecx
	movl tmem(%ecx), %eax		# indices of texels s .. s+3 (bytes)
	TFQPAIR 0
	shrl $16, %eax
	TFQPAIR 4
	addl $4, %ebx
	addl $8, %ebp
	subl $4, %edi
	cmpl $4, %edi
	jae .Ltfql\@
	shll $16, %ebx
	orl tf_frac, %ebx
	movl $tp0, %esi
.Ltfqt\@:
	testl %edi, %edi
	jz .Ltfqe\@
	TFC8
.Ltfqe\@:
	.endm

	.macro TFC4
.Ltfc4\@:
	movl %ebx, %eax
	sarl $16, %eax
	xorl tf_xs, %eax
	movl %eax, %edx
	shrl $1, %edx
	addl tf_row, %edx
	andl $0xFFF, %edx
	movzbl tmem(%edx), %ecx
	testl $1, %eax
	jnz .Ltfc4o\@
	shrl $4, %ecx
.Ltfc4o\@:
	andl $15, %ecx
	orl tf_pal, %ecx
	movl pal16(,%ecx,4), %eax
	movl %ecx, tf_lidx
	TFCW
	addl $2, %ebp
	addl tr_sx, %ebx
	decl %edi
	jnz .Ltfc4\@
	.endm

.macro TFA wrap
.Ltfal\@:
	movl %ebx, %eax
	sarl $16, %eax
	.if \wrap
	TPWRAP %eax, TP_SLO, TP_SHI, TP_SMIR, TP_SAND
	.endif
	xorl tf_xs, %eax
	movl tf_row, %ecx
	call *TP_DEC(%esi)
	movl %eax, tf_last
	movl %eax, %edx
	shrl $24, %edx
	cmpl tf_thr, %edx		# alpha compare (0: none)
	jb .Ltfa6\@
	.ifdef DEBUG
	incl st_px
	.endif
	andl $0x00F8F8F8, %eax		# RGBA5551 as fb_write16
	movl %eax, %edx
	shll $8, %edx
	andl $0xF800, %edx
	movl %eax, %ecx
	shrl $5, %ecx
	andl $0x07C0, %ecx
	orl %ecx, %edx
	shrl $18, %eax
	orl %eax, %edx
	orl $1, %edx
	movl %ebp, %eax
	xorl $2, %eax
	andl $RDRAM_MASK, %eax
	movw %dx, rdram(%eax)
.Ltfa6\@:	addl $2, %ebp
	addl tr_sx, %ebx
	decl %edi
	jnz .Ltfal\@
.endm

# The fast row (tf_check): TEXEL0 straight through, t fixed along the row
.Ltr_fast:
	pushl %ebp
	movl $tp0, %esi
	movl pix_t, %edx
	subl TP_ULT(%esi), %edx
	addl TP_RND(%esi), %edx
	sarl $16, %edx
	TPWRAP %edx, TP_TLO, TP_THI, TP_TMIR, TP_TAND
	TPODD %edx, %ecx
	movl %ecx, tf_xs
	TPROW %edx
	movl %edx, tf_row
	movl pix_s, %ebx
	subl TP_ULS(%esi), %ebx
	addl TP_RND(%esi), %ebx
	movl pix_addr, %ebp
	call tf_span			# (CF: the row's s needs wrapping)
	jc 1f
	cmpl $8, tf_ci
	je 3f
	cmpl $4, tf_ci
	je 4f
	TFA 0
	jmp 2f
3:	cmpl $0x10000, tr_sx		# one texel per pixel: two at a time
	je 6f
	TFC8
	jmp 5f
6:	call tfq_ok			# four texels per step?
	jc 7f
	TFC8Q
	jmp 5f
7:	TFC8P
	jmp 5f
4:	call tf4_ok			# texel pairs in one byte?
	jc 8f
	TFC4P
	jmp 5f
8:	TFC4
5:	movl tf_lidx, %eax		# the last texel, decoded
	movl pal_tab(,%eax,4), %eax
	movl %eax, tf_last
	jmp 2f
1:	TFA 1
2:
	movl tf_last, %eax		# what the slow path leaves behind
	movl %eax, px+S_T0*4
	movl %eax, px+S_COMB*4
	popl %ebp
	jmp .Ltr_next
# TFBT bits -- the second fast row for 4 / 8-bit I or IA texels under a
# constant colour blended over memory: the texel index gives the alpha
# (tfa: the texel's alpha through the combiner), then the blend tables
	.macro TFBT bits
.Ltbl\@:
	movl %ebx, %eax
	sarl $16, %eax
	xorl tf_xs, %eax
	movl %eax, tf_ls
	.if \bits == 4
	movl %eax, %edx
	shrl $1, %edx
	addl tf_row, %edx
	andl $0xFFF, %edx
	movzbl tmem(%edx), %ecx
	testl $1, %eax
	jnz .Ltb1\@
	shrl $4, %ecx
.Ltb1\@:
	andl $15, %ecx
	.else
	addl tf_row, %eax
	andl $0xFFF, %eax
	movzbl tmem(%eax), %ecx
	.endif
	movl %ecx, tf_lidx
	movzbl tfa(%ecx), %ecx		# alpha
	cmpl tf_thr, %ecx
	jb .Ltbn\@
	.ifdef DEBUG
	incl st_px
	.endif
	cmpl $255, %ecx			# the colour itself
	je .Ltbc\@
	movl %ebp, %eax
	xorl $2, %eax
	andl $RDRAM_MASK, %eax
	movzwl rdram(%eax), %eax
	testl %ecx, %ecx		# memory itself
	jz .Ltbm\@
	btl %ecx, tfb_ok
	jc .Ltbu\@
	call tfb_build
.Ltbu\@:
	pushl %ebx
	leal (%ecx,%ecx,2), %ebx	# tfb_t + a * 192
	shll $6, %ebx
	addl $tfb_t, %ebx
	movl %eax, %edx
	shrl $11, %edx
	movzwl (%ebx,%edx,2), %ecx
	movl %eax, %edx
	shrl $6, %edx
	andl $31, %edx
	orw 64(%ebx,%edx,2), %cx
	shrl $1, %eax
	andl $31, %eax
	orw 128(%ebx,%eax,2), %cx
	popl %ebx
	movl %ecx, %eax
.Ltbm\@:
	orl $1, %eax
	jmp .Ltbw\@
.Ltbc\@:
	movl tf_p16, %eax
.Ltbw\@:
	movl %ebp, %edx
	xorl $2, %edx
	andl $RDRAM_MASK, %edx
	movw %ax, rdram(%edx)
.Ltbn\@:
	addl $2, %ebp
	addl tr_sx, %ebx
	decl %edi
	jnz .Ltbl\@
	.endm

# TFBL ch -- tf_out byte ch = ((P - M) * a + 255 * M) / 255 as BXCH (P
# tf_comb, M tf_mem, a %ecx; eax, edx, ebx clobbered)
	.macro TFBL ch
	movzbl tf_comb+\ch, %eax
	movzbl tf_mem+\ch, %edx
	subl %edx, %eax
	leal (%eax,%ecx), %ebx
	subl %ecx, %eax
	movl qsq(,%ebx,4), %ebx
	subl qsq(,%eax,4), %ebx
	movl %edx, %eax
	shll $8, %eax
	subl %edx, %eax
	addl %eax, %ebx
	movl %ebx, %eax
	shrl $8, %eax
	leal 1(%ebx,%eax), %eax
	shrl $8, %eax
	movb %al, tf_out+\ch
	.endm

.macro TFB wrap
.Ltfbl\@:
	movl %ebx, %eax
	sarl $16, %eax
	.if \wrap
	TPWRAP %eax, TP_SLO, TP_SHI, TP_SMIR, TP_SAND
	.endif
	xorl tf_xs, %eax
	movl tf_row, %ecx
	call *TP_DEC(%esi)
	movl %eax, tf_last
	cmpl tfb_lt, %eax		# the same texel as the last: its COMB
	jne .Ltfbm\@
	cmpl $0, tfb_lv
	je .Ltfbm\@
	movl tfb_la, %ecx
	jmp .Ltfbr\@
.Ltfbm\@:
	movl %eax, tfb_lt
	movl $1, tfb_lv
	shrl $24, %eax			# alpha
	testl $TFM_AMUL, tf_mode
	jz .Ltfb2\@
	testl $TFM_ATC, tf_mode		# the texel as C: C + C >> 7
	jz .Ltfb3\@
	movl %eax, %edx
	shrl $7, %edx
	addl %edx, %eax
.Ltfb3\@:	movl tf_ac, %ecx		# (A * C') >> 8 by quarter squares
	leal (%eax,%ecx), %edx
	subl %ecx, %eax
	movl qsq(,%edx,4), %edx
	subl qsq(,%eax,4), %edx
	shrl $8, %edx
	movl %edx, %eax
.Ltfb2\@:	movl %eax, %ecx			# ecx = alpha
	shll $24, %eax
	testl $TFM_RGBC, tf_mode
	jz .Ltfb4\@
	orl tf_rgb, %eax
	jmp .Ltfb5\@
.Ltfb4\@:	movl tf_last, %edx
	andl $0x00FFFFFF, %edx
	orl %edx, %eax
.Ltfb5\@:	movl %eax, tf_comb
	movl %ecx, tfb_la
.Ltfbr\@:
	cmpl tf_thr, %ecx		# alpha compare
	jb .Ltfb6\@
	testl $TFM_BLEND, tf_mode
	jz .Ltfb7\@
	cmpl $255, %ecx			# a = 255: the input; 0: memory
	je .Ltfb7\@
	movl %ebp, %eax
	xorl $2, %eax
	andl $RDRAM_MASK, %eax
	movzwl rdram(%eax), %eax
	testl $TFM_RGBC, tf_mode	# a constant colour: by tables
	jnz .Ltfbt\@
	movl rgba16_lut(,%eax,4), %eax
	testl %ecx, %ecx
	jz .Ltfb8\@
	movl %eax, tf_mem
	pushl %ebx
	TFBL 0
	TFBL 1
	TFBL 2
	popl %ebx
	movl tf_out, %eax
	jmp .Ltfb8\@
.Ltfb7\@:	movl tf_comb, %eax
.Ltfb8\@:
	.ifdef DEBUG
	incl st_px
	.endif
	andl $0x00F8F8F8, %eax		# RGBA5551 as fb_write16
	movl %eax, %edx
	shll $8, %edx
	andl $0xF800, %edx
	movl %eax, %ecx
	shrl $5, %ecx
	andl $0x07C0, %ecx
	orl %ecx, %edx
	shrl $18, %eax
	orl %eax, %edx
	orl $1, %edx
	movl %ebp, %eax
	xorl $2, %eax
	andl $RDRAM_MASK, %eax
	movw %dx, rdram(%eax)
.Ltfb6\@:	addl $2, %ebp
	addl tr_sx, %ebx
	decl %edi
	jnz .Ltfbl\@
	jmp .Ltfbe\@
.Ltfbt\@:				# memory word eax, alpha ecx
	btl %ecx, tfb_ok
	jc .Ltfbu\@
	call tfb_build
.Ltfbu\@:
	pushl %ebx
	leal (%ecx,%ecx,2), %ebx	# tfb_t + a * 192
	shll $6, %ebx
	addl $tfb_t, %ebx
	movl %eax, %edx
	shrl $11, %edx
	movzwl (%ebx,%edx,2), %ecx
	movl %eax, %edx
	shrl $6, %edx
	andl $31, %edx
	orw 64(%ebx,%edx,2), %cx
	shrl $1, %eax
	andl $31, %eax
	orw 128(%ebx,%eax,2), %cx
	popl %ebx
	.ifdef DEBUG
	incl st_px
	.endif
	orl $1, %ecx
	movl %ebp, %eax
	xorl $2, %eax
	andl $RDRAM_MASK, %eax
	movw %cx, rdram(%eax)
	jmp .Ltfb6\@
.Ltfbe\@:
.endm

# The second fast row (tf_on = 2): R,G,B TEXEL0's or a constant, alpha
# TEXEL0's or its product with a constant, alpha compare, then the input
# as it is or blended over memory (IN * A + MEM * (1 - A))
.Ltr_fast2:
	pushl %ebp
	movl $tp0, %esi
	movl pix_t, %edx
	subl TP_ULT(%esi), %edx
	addl TP_RND(%esi), %edx
	sarl $16, %edx
	TPWRAP %edx, TP_TLO, TP_THI, TP_TMIR, TP_TAND
	TPODD %edx, %ecx
	movl %ecx, tf_xs
	TPROW %edx
	movl %edx, tf_row
	movl pix_s, %ebx
	subl TP_ULS(%esi), %ebx
	addl TP_RND(%esi), %ebx
	movl pix_addr, %ebp
	call tf_span			# (CF: the row's s needs wrapping)
	jc 1f
	cmpl $4, tf_tb			# I / IA texels, a constant colour
	je 3f				# blended: by the alpha map
	cmpl $8, tf_tb
	je 4f
	TFB 0
	jmp 2f
3:	TFBT 4
	jmp 5f
4:	TFBT 8
5:	movl tf_ls, %eax		# the last texel decoded, its COMB
	movl tf_row, %ecx
	call *TP_DEC(%esi)
	movl %eax, tf_last
	movl tf_lidx, %eax
	movzbl tfa(%eax), %eax
	shll $24, %eax
	orl tf_rgb, %eax
	movl %eax, tf_comb
	movl $0, tfb_lv			# (TFB's memo: not this texel)
	jmp 2f
1:	TFB 1
2:
	movl tf_last, %eax		# what the slow path leaves behind
	movl %eax, px+S_T0*4
	movl tf_comb, %eax
	movl %eax, px+S_COMB*4
	popl %ebp
	jmp .Ltr_next
.Ltr_done:
	popl %ebp
	popl %edi
	popl %esi
	popl %ebx
	ret

# tf_check -- tf_on = 1 when a texture rectangle's pixels are TEXEL0
# written as it is: 1 cycle, no depth, the combiner TEXEL0 whole, at most
# an alpha compare (no coverage from alpha), a blender that gives its input
# back, a 16-bit image, no flip, no tile shift, and point sampling (or the
# filter on whole texels only, which gives those texels).  Exact: the
# pixels, and the state the slow path leaves (COMB, TEXEL0).
	.bss
	.balign 4
tf_on:		.space 4
tf_thr:		.space 4		# alpha below this: not written
tf_xs:		.space 4
tf_row:		.space 4
tf_last:	.space 4
tf_mode:	.space 4		# TFM_*
tf_ci:		.space 4		# tf_on 1, CI texels: 8 / 4 bits, else 0
tf_pal:		.space 4		# palette << 4 (CI4)
tf_thr24:	.space 4		# tf_thr << 24
tf_lidx:	.space 4		# last palette index
tf_frac:	.space 4		# (TFC8Q: s's fraction)
tfb_p:		.space 4		# colour of the blend tables (+ 1 << 24:
					# none yet)
tfb_ok:		.space 32		# bit per alpha: tfb_t[a] built
tfb_lt:		.space 4		# last texel, its alpha (COMB: tf_comb)
tfb_la:		.space 4
tfb_lv:		.space 4		# (valid)
tf_tb:		.space 4		# TFBT: 4 / 8-bit I / IA texels, else 0
tf_ls:		.space 4		# TFBT: last s (swapped)
tf_p16:		.space 4		# TFBT: the colour packed
tfa:		.space 256		# TFBT: alpha by texel index
tfb_t:		.space 256*96*2		# [a][R, G, B][m5] -> packed bits
tf_rgb:		.space 4		# constant R,G,B (TFM_RGBC)
tf_ac:		.space 4		# the constant factor (TFM_AMUL)
tf_comb:	.space 4
tf_mem:		.space 4
tf_out:		.space 4
	.set TFM_RGBC,	1		# R,G,B a constant
	.set TFM_AMUL,	2		# alpha = texel alpha times tf_ac
	.set TFM_ATC,	4		# (the texel is C: C + C >> 7)
	.set TFM_BLEND,	8		# IN * A + MEM * (1 - A)
	.text
tf_check:
	movl $0, tf_on
	movl $0, tf_tb
	movl $0, tfb_lv
	movl $0, tf_mode
	cmpl $0, pp_cycle
	jne 9f
	movl pp_zcmp, %eax
	orl pp_zupd, %eax
	orl pp_smp1, %eax
	orl tr_flip, %eax
	jnz 9f
	cmpl $0, pp_smp0
	je 9f
	cmpl $fb_write16, pp_fbw
	jne 9f
	cmpl $0, pp_cvgsel		# coverage from alpha without FORCE_BL
	je 1f
	cmpl $0, pp_force
	je 9f
1:	movl $tp0, %ecx			# sampling
	cmpl $0, TP_SH(%ecx)
	jne 9f
	cmpl $0, TP_BIL(%ecx)
	je 3f
	movl tr_s, %eax			# the filter: whole texels only
	subl TP_ULS(%ecx), %eax
	movl tr_t, %edx
	subl TP_ULT(%ecx), %edx
	orl %edx, %eax
	orl tr_ds, %eax
	orl tr_dt, %eax
	testl $0xF800, %eax
	jnz 9f
3:	cmpl $0, pp_nbl			# blender: the input, or IN*A + MEM*(1-A)
	je 2f
	cmpl $1, pp_nbl
	jne 9f
	cmpl $bx_m, pp_bx+BX_CODE
	jne 1f
	cmpl $bl_in, pp_bx+BX_M
	je 2f
	jmp 9f
1:	cmpl $bx_inv, pp_bx+BX_CODE
	jne 9f
	cmpl $bl_in, pp_bx+BX_P
	jne 9f
	cmpl $mem_c, pp_bx+BX_M
	jne 9f
	cmpl $px+S_COMB*4+3, pp_bx+BX_A
	jne 9f
	cmpl $fb_read16, pp_fbr
	jne 9f
	orl $TFM_BLEND, tf_mode
2:	xorl %eax, %eax			# alpha compare: alpha >= max(blend, 1)
	cmpl $0, pp_acmp
	je 4f
	movzbl blend_c+3, %eax
	cmpl $1, %eax
	adcl $0, %eax
4:	movl %eax, tf_thr
	movl pp_cx+CX_KR, %eax		# combiner
	cmpl $cx_copy4, %eax
	jne 5f
	cmpl $px+S_T0*4, pp_cx+CX_P+12
	jne 9f
	movl $1, tf_on			# TEXEL0 whole
	cmpl $0, tf_mode
	je tf_ci_check
	movl $2, tf_on
	jmp 9f
5:	cmpl $cx_copy3, %eax		# R,G,B: one colour
	jne 9f
	movl pp_cx+CX_P+12, %eax
	cmpl $px+S_T0*4, %eax
	je 6f
	call tf_const
	jc 9f
	movl (%eax), %eax
	andl $0x00FFFFFF, %eax
	movl %eax, tf_rgb
	orl $TFM_RGBC, tf_mode
	cmpl tfb_p, %eax		# another colour: the blend tables again
	je 6f
	movl %eax, tfb_p
	movl $0, tfb_ok
	movl $0, tfb_ok+4
	movl $0, tfb_ok+8
	movl $0, tfb_ok+12
	movl $0, tfb_ok+16
	movl $0, tfb_ok+20
	movl $0, tfb_ok+24
	movl $0, tfb_ok+28
6:	movl pp_cx+CX_KA, %eax		# alpha: TEXEL0's, or times a constant
	cmpl $cx_a_copy, %eax
	jne 7f
	cmpl $px+S_T0*4+3, pp_cx+CX_P+48+12
	jne 9f
	jmp 8f
7:	cmpl $cx_a_mul, %eax
	jne 9f
	movl pp_cx+CX_P+48, %eax	# A * C'
	cmpl $px+S_T0*4+3, %eax
	jne 1f
	movl pp_cx+CX_P+48+8, %eax	# A the texel, C constant: C' = C + C>>7
	call tf_const
	jc 9f
	movzbl (%eax), %eax
	movl %eax, %edx
	shrl $7, %edx
	addl %edx, %eax
	jmp 2f
1:	cmpl $px+S_T0*4+3, pp_cx+CX_P+48+8
	jne 9f
	call tf_const			# C the texel, A constant
	jc 9f
	movzbl (%eax), %eax
	orl $TFM_ATC, tf_mode
2:	movl %eax, tf_ac
	orl $TFM_AMUL, tf_mode
8:	movl $2, tf_on
	jmp tfb_map
9:	ret

# tfb_map -- tf_on 2 with a constant colour blended over memory and I / IA
# texels of 4 or 8 bits: tf_tb = 4 / 8 and tfa[index] = the texel's alpha
# through the combiner (as TFB computes it), tf_p16 = the colour packed
tfb_map:
	movl $0, tf_tb
	movl tf_mode, %eax
	andl $TFM_RGBC | TFM_BLEND, %eax
	cmpl $TFM_RGBC | TFM_BLEND, %eax
	jne 9f
	movl tp0+TP_DEC, %eax
	movl $i4_tab, %edx		# alpha of index k: table byte 3 ...
	movl $16, %ecx
	cmpl $dec_i4, %eax
	je 1f
	movl $ia4_tab, %edx
	cmpl $dec_ia4, %eax
	je 1f
	movl $256, %ecx
	xorl %edx, %edx			# ... or k itself (I8) ...
	cmpl $dec_i8, %eax
	je 1f
	movl $1, %edx			# ... or i4_tab[k & 15] (IA8)
	cmpl $dec_ia8, %eax
	jne 9f
1:	pushl %ebx
	pushl %esi
	movl %ecx, %esi
	shrl $2, %ecx			# 4 / 64 ...
	cmpl $4, %ecx
	je 2f
	movl $8, %ecx
2:	movl %ecx, tf_tb
	xorl %ebx, %ebx			# k
3:	movl %ebx, %eax			# texel alpha
	cmpl $1, %edx
	ja 4f
	je 5f
	jmp 6f				# I8: k
5:	andl $15, %eax			# IA8
	movzbl i4_tab+3(,%eax,4), %eax
	jmp 6f
4:	movzbl 3(%edx,%ebx,4), %eax	# I4 / IA4 tables
6:	testl $TFM_AMUL, tf_mode	# as TFB: (A * C') >> 8
	jz 7f
	testl $TFM_ATC, tf_mode
	jz 8f
	movl %eax, %ecx
	shrl $7, %ecx
	addl %ecx, %eax
8:	pushl %edx
	movl tf_ac, %ecx
	leal (%eax,%ecx), %edx
	subl %ecx, %eax
	movl qsq(,%edx,4), %edx
	subl qsq(,%eax,4), %edx
	shrl $8, %edx
	movl %edx, %eax
	popl %edx
7:	movb %al, tfa(%ebx)
	incl %ebx
	cmpl %esi, %ebx
	jb 3b
	popl %esi
	popl %ebx
	movl tf_rgb, %eax		# the colour packed as fb_write16
	andl $0x00F8F8F8, %eax
	movl %eax, %edx
	shll $8, %edx
	andl $0xF800, %edx
	movl %eax, %ecx
	shrl $5, %ecx
	andl $0x07C0, %ecx
	orl %ecx, %edx
	shrl $18, %eax
	orl %eax, %edx
	orl $1, %edx
	movl %edx, tf_p16
9:	ret

# tf_ci_check -- tf_on = 1 with CI texels: the packed palette (pal16) for
# the entries the tile uses, tf_ci = 8 / 4 (0: other formats)
tf_ci_check:
	movl $0, tf_ci
	movl tp0+TP_DEC, %eax
	movl $8, %edx
	cmpl $dec_ci8, %eax
	je 1f
	cmpl $dec_ci8ia, %eax
	je 1f
	movl $4, %edx
	cmpl $dec_ci4, %eax
	je 1f
	cmpl $dec_ci4ia, %eax
	je 1f
	ret
1:	movl %edx, tf_ci
	movl tf_thr, %eax
	shll $24, %eax
	movl %eax, tf_thr24
	movl tp0+TP_PAL, %eax
	movl %eax, tf_pal
	movl pal_ver, %eax		# blocks packed for this palette
	cmpl pal16_ver, %eax
	je 2f
	movl %eax, pal16_ver
	movl $0, pal16_ok
2:	movl $0xFFFF, %eax		# CI8: all 16 blocks; CI4: its own
	cmpl $8, %edx
	je 3f
	movl tf_pal, %ecx
	shrl $4, %ecx
	movl $1, %eax
	shll %cl, %eax
3:	movl %eax, %edx
	notl %edx
	orl pal16_ok, %edx
	notl %edx			# blocks wanted, not packed
	orl %eax, pal16_ok
	testl %edx, %edx
	jz 9f
	pushl %ebx
	xorl %ebx, %ebx
4:	btl %ebx, %edx
	jnc 6f
	pushl %edx
	movl %ebx, %ecx
	shll $4, %ecx
5:	movl pal_tab(,%ecx,4), %eax	# pack as fb_write16, alpha on top
	movl %eax, %edx
	andl $0xFF000000, %edx
	pushl %edx
	andl $0x00F8F8F8, %eax
	movl %eax, %edx
	shll $8, %edx
	andl $0xF800, %edx
	pushl %ecx
	movl %eax, %ecx
	shrl $5, %ecx
	andl $0x07C0, %ecx
	orl %ecx, %edx
	popl %ecx
	shrl $18, %eax
	orl %eax, %edx
	orl $1, %edx
	popl %eax
	orl %eax, %edx
	movl %edx, pal16(,%ecx,4)
	incl %ecx
	testl $15, %ecx
	jnz 5b
	popl %edx
6:	incl %ebx
	cmpl $16, %ebx
	jb 4b
	popl %ebx
9:	ret

# tfb_build(ecx=alpha) -- tfb_t[a]: for the constant colour tf_rgb, each
# 5-bit memory channel blended IN*A + MEM*(1-A) as bx_inv does and packed
# as fb_write16 (R << 11, G << 6, B << 1); keeps every register
tfb_build:
	pushal
	btsl %ecx, tfb_ok
	leal (%ecx,%ecx,2), %edi	# &tfb_t[a]
	shll $6, %edi
	addl $tfb_t, %edi
	xorl %esi, %esi			# channel
1:	xorl %ebx, %ebx			# m5
2:	movl %ebx, %eax
	call exp5			# M (as rgba16_lut)
	movl %eax, %edx
	movzbl tf_rgb(%esi), %eax	# P
	subl %edx, %eax			# BXCH
	leal (%eax,%ecx), %ebp
	subl %ecx, %eax
	movl qsq(,%ebp,4), %ebp
	subl qsq(,%eax,4), %ebp
	movl %edx, %eax
	shll $8, %eax
	subl %edx, %eax
	addl %eax, %ebp
	movl %ebp, %eax
	shrl $8, %eax
	leal 1(%ebp,%eax), %eax
	shrl $8, %eax
	shrl $3, %eax			# top five bits, packed
	pushl %ecx
	movb tfb_sh(%esi), %cl
	shll %cl, %eax
	popl %ecx
	movw %ax, (%edi)
	addl $2, %edi
	incl %ebx
	cmpl $32, %ebx
	jb 2b
	incl %esi
	cmpl $3, %esi
	jb 1b
	popal
	ret
	.section .rodata
tfb_sh:	.byte 11, 6, 1
	.text

# tf4_ok(ebx=s 16.16, ebp=image address) -> CF clear for TFC4P: one texel
# per pixel, and the pixel that starts an image word has an even s
tf4_ok:
	cmpl $0x10000, tr_sx
	jne 8f
	movl %ebx, %eax
	sarl $16, %eax
	testl $2, %ebp			# (a first pixel alone: s + 1)
	jz 1f
	incl %eax
1:	testl $1, %eax
	jnz 8f
	clc
	ret
8:	stc
	ret

# tfq_ok(ebx=s 16.16, edi=pixels, ebp=image address) -> CF clear when the
# row can go four texels at a time (TFC8Q): one texel per pixel, the pixel
# at the first texel quad starts an image word, the row's TMEM bytes do
# not wrap
tfq_ok:
	cmpl $0x10000, tr_sx
	jne 8f
	movl %ebx, %eax			# pixels to the quad: (-s) & 3
	sarl $16, %eax
	negl %eax
	andl $3, %eax
	leal (%ebp,%eax,2), %edx
	testl $2, %edx
	jnz 8f
	movl %edi, %edx
	subl %eax, %edx
	cmpl $4, %edx
	jl 8f
	movl tf_row, %edx		# row + (last s | 7) within TMEM
	testl %edx, %edx
	js 8f
	movl %ebx, %eax
	sarl $16, %eax
	addl %edi, %eax
	decl %eax
	orl $7, %eax
	addl %edx, %eax
	cmpl $0xFFF, %eax
	ja 8f
	clc
	ret
8:	stc
	ret

# tf_span(ebx=first s 16.16 from the origin, edi=pixels; esi=tp) -> CF
# clear when every s of the row is a texel the wrap leaves as it is
tf_span:
	pushl %ebx
	movl %edi, %eax			# last = first + (n - 1) * step
	decl %eax
	imull tr_sx, %eax
	addl %ebx, %eax
	sarl $16, %eax
	sarl $16, %ebx
	cmpl %eax, %ebx			# ebx = low, eax = high
	jle 1f
	xchgl %eax, %ebx
1:	cmpl TP_SLO(%esi), %ebx
	jl 8f
	cmpl TP_SHI(%esi), %eax
	jg 8f
	cmpl $-1, TP_SAND(%esi)
	je 2f
	testl %ebx, %ebx
	js 8f
	cmpl TP_SAND(%esi), %eax
	jg 8f
2:	popl %ebx
	clc
	ret
8:	popl %ebx
	stc
	ret

# tf_const(eax=input byte address) -> CF clear when it is constant over a
# primitive (PRIM, ENV, 1, 0)
tf_const:
	cmpl $px+S_PRIM*4, %eax
	jb 9f
	cmpl $px+S_PRIM*4+4, %eax
	jb 8f
	cmpl $px+S_ENV*4, %eax
	jb 9f
	cmpl $px+S_ZERO*4+4, %eax	# ENV, ONE, ZERO (consecutive)
	jb 8f
9:	stc
	ret
8:	clc
	ret

# ------------------------------------------------------------------ triangles

	.bss
	.balign 8
tri_v:		.space 12		# sorted vertex pointers
tri_ddx:	.space 8*4		# float gradients per x
tri_ddy:	.space 8*4
tri_base:	.space 8*4		# value at (0,0)
tri_inv:	.space 4		# 1 / area
tri_y:		.space 4		# current scanline
tri_x:		.space 4
tri_xe:		.space 4
tri_f:		.space 4		# float scratch
tri_yc:		.space 4
tri_dx02:	.space 4
tri_dx01:	.space 4
tri_dx12:	.space 4
tri_cw:		.space 4
span_fix:	.space 5*4		# Z R G B A in fixed point
span_step:	.space 5*4
span_tex:	.space 4		# texture coordinates needed
span_sq:	.space 4		# floats at the current chunk start
span_tq:	.space 4
span_q:		.space 4

span_ds:	.space 4
span_dt:	.space 4
span_n:		.space 4		# pixels left in the chunk
	.text

	.section .rodata
	.balign 4
f_half:		.float 0.5
f_eight:	.float 8.0
f_65536:	.float 65536.0
f_256:		.float 256.0
f_tiny:		.float 0.000001
f_big:		.float 10000000.0
f_nbig:		.float -10000000.0
	.text

# raster_tri(eax, edx, ecx = vertex pointers)
	.globl raster_tri
raster_tri:
	cmpl $0, ras_skip_n		# frame skipping: this task drawn?
	je 0f
	call ras_mark
	jc ras_none
0:
	.ifdef DEBUG
	incl st_tri
	.endif
	pushl %ebx
	pushl %esi
	pushl %edi
	pushl %ebp
	movl %eax, tri_v
	movl %edx, tri_v+4
	movl %ecx, tri_v+8
	cmpl $0, pp_dirty
	je 0f
	call pp_setup
0:	cmpl $2, pp_cycle		# triangles need 1/2-cycle mode
	jae .Ltri_out
	fnstcw tri_cw			# rasterize with round-down
	fldcw fpu_cw_floor
	# sort by y (3 compares)
	movl $tri_v, %esi
	call sort2_01
	call sort2_12
	call sort2_01
	movl tri_v, %eax
	movl tri_v+4, %edx
	movl tri_v+8, %ecx
	# area = (x1-x0)(y2-y0) - (x2-x0)(y1-y0)
	flds RV_X(%edx)
	fsubs RV_X(%eax)		# x1-x0
	flds RV_Y(%ecx)
	fsubs RV_Y(%eax)		# y2-y0
	fmulp
	flds RV_X(%ecx)
	fsubs RV_X(%eax)
	flds RV_Y(%edx)
	fsubs RV_Y(%eax)
	fmulp
	fsubrp				# st = area
	fld %st(0)
	fabs
	fcomps f_tiny
	fnstsw %ax
	sahf
	jb .Ltri_pop1
	fld1
	fdivp				# 1/area
	fstps tri_inv
	movl tri_v, %eax
	movl tri_v+4, %edx
	movl tri_v+8, %ecx
	xorl %ebx, %ebx			# attribute index
1:	# d1 = A1-A0, d2 = A2-A0
	flds RV_ATTR(%edx,%ebx,4)
	fsubs RV_ATTR(%eax,%ebx,4)	# d1
	flds RV_ATTR(%ecx,%ebx,4)
	fsubs RV_ATTR(%eax,%ebx,4)	# d2 d1
	# ddx = (d1*(y2-y0) - d2*(y1-y0)) / area
	flds RV_Y(%ecx)
	fsubs RV_Y(%eax)
	fmul %st(2), %st		# d1*(y2-y0)
	flds RV_Y(%edx)
	fsubs RV_Y(%eax)
	fmul %st(2), %st		# d2*(y1-y0)
	fsubrp
	fmuls tri_inv
	fstps tri_ddx(,%ebx,4)
	# ddy = (d2*(x1-x0) - d1*(x2-x0)) / area
	flds RV_X(%edx)
	fsubs RV_X(%eax)
	fmul %st(1), %st		# d2*(x1-x0)
	flds RV_X(%ecx)
	fsubs RV_X(%eax)
	fmul %st(3), %st		# d1*(x2-x0)
	fsubrp
	fmuls tri_inv
	fstps tri_ddy(,%ebx,4)
	fstp %st(0)
	fstp %st(0)
	# base = A0 - x0*ddx - y0*ddy
	flds RV_ATTR(%eax,%ebx,4)
	flds RV_X(%eax)
	fmuls tri_ddx(,%ebx,4)
	fsubrp
	flds RV_Y(%eax)
	fmuls tri_ddy(,%ebx,4)
	fsubrp
	fstps tri_base(,%ebx,4)
	incl %ebx
	cmpl $8, %ebx
	jb 1b

	# edge slopes dx/dy (0 when an edge is flat)
	movl $tri_dx02, %edi
	movl tri_v, %eax
	movl tri_v+8, %edx
	call slope
	movl $tri_dx01, %edi
	movl tri_v, %eax
	movl tri_v+4, %edx
	call slope
	movl $tri_dx12, %edi
	movl tri_v+4, %eax
	movl tri_v+8, %edx
	call slope

	movl pp_smp0, %eax
	orl pp_smp1, %eax
	movl %eax, span_tex
	call tp_prep_all

	# rows: ceil(y0 - 0.5) .. ceil(y2 - 0.5)
	movl tri_v, %eax
	flds RV_Y(%eax)
	call ceil_half
	cmpl sc_y0, %eax
	jge 2f
	movl sc_y0, %eax
2:	movl %eax, tri_y
	movl tri_v+8, %eax
	flds RV_Y(%eax)
	call ceil_half
	cmpl sc_y1, %eax
	jle 3f
	movl sc_y1, %eax
3:	cmpl $480, %eax
	jle 4f
	movl $480, %eax
4:	movl %eax, %ebp			# ebp = end row
.Lrow:
	movl tri_y, %eax
	cmpl %ebp, %eax
	jge .Ltri_done
	fildl tri_y			# yc = y + 0.5
	fadds f_half
	fstps tri_yc
	# long edge: xa = x0 + (yc - y0) * dx02
	movl tri_v, %eax
	flds tri_yc
	fsubs RV_Y(%eax)
	fmuls tri_dx02
	fadds RV_X(%eax)
	# short edge
	movl tri_v+4, %edx
	flds tri_yc
	fcomps RV_Y(%edx)
	fnstsw %ax
	sahf
	jae 5f
	movl tri_v, %eax		# upper half: 0 -> 1
	flds tri_yc
	fsubs RV_Y(%eax)
	fmuls tri_dx01
	fadds RV_X(%eax)
	jmp 6f
5:	flds tri_yc			# lower half: 1 -> 2
	fsubs RV_Y(%edx)
	fmuls tri_dx12
	fadds RV_X(%edx)
6:	fcom %st(1)			# st0 = xb, st1 = xa: order them
	fnstsw %ax
	sahf
	jbe 7f
	fxch
7:	# st0 = left, st1 = right
	call ceil_half
	cmpl sc_x0, %eax
	jge 8f
	movl sc_x0, %eax
8:	movl %eax, tri_x
	call ceil_half
	cmpl sc_x1, %eax
	jle 9f
	movl sc_x1, %eax
9:	cmpl cimg_w, %eax
	jle 10f
	movl cimg_w, %eax
10:	movl %eax, tri_xe
	cmpl tri_x, %eax
	jle 11f
	call span
11:	incl tri_y
	jmp .Lrow

.Ltri_pop1:
	fstp %st(0)
	fldcw tri_cw
	jmp .Ltri_out
.Ltri_done:
	fldcw tri_cw
.Ltri_out:
	popl %ebp
	popl %edi
	popl %esi
	popl %ebx
	ret

# sort helpers on tri_v (by RV_Y)
sort2_01:
	movl tri_v, %eax
	movl tri_v+4, %edx
	flds RV_Y(%edx)
	fcomps RV_Y(%eax)
	fnstsw %ax
	sahf
	jae 1f
	movl tri_v, %eax
	movl %edx, tri_v
	movl %eax, tri_v+4
1:	ret
sort2_12:
	movl tri_v+4, %eax
	movl tri_v+8, %edx
	flds RV_Y(%edx)
	fcomps RV_Y(%eax)
	fnstsw %ax
	sahf
	jae 1f
	movl tri_v+4, %eax
	movl %edx, tri_v+4
	movl %eax, tri_v+8
1:	ret

# slope(eax=top, edx=bottom, edi=out): (xb-xa)/(yb-ya), 0 if flat
slope:
	movl %eax, %ecx			# fnstsw below needs %ax
	flds RV_Y(%edx)
	fsubs RV_Y(%ecx)
	fld %st(0)
	fabs
	fcomps f_tiny
	fnstsw %ax
	sahf
	jae 1f
	fstp %st(0)
	movl $0, (%edi)
	ret
1:	flds RV_X(%edx)
	fsubs RV_X(%ecx)
	fdivp
	fstps (%edi)
	ret

# ceil_half(st0 = v) -> eax = ceil(v - 0.5), pops.  (CW rounds down.)
ceil_half:
	fcoms f_big			# keep the integer conversion in range:
	fnstsw %ax			# edges beyond +-1e7 px are off screen anyway
	sahf
	jbe 1f
	fstp %st(0)
	flds f_big
1:	fcoms f_nbig
	fnstsw %ax
	sahf
	jae 2f
	fstp %st(0)
	flds f_nbig
2:	fsubs f_half
	fchs
	fistpl tri_f			# floor(-(v-0.5))
	movl tri_f, %eax
	negl %eax
	ret

# attr_at(ebx=index, st: x y) -> st: value x y   (base + x*ddx + y*ddy)
	.macro ATTR_AT i
	flds tri_base+\i*4
	fld %st(1)
	fmuls tri_ddx+\i*4
	faddp
	fld %st(2)
	fmuls tri_ddy+\i*4
	faddp
	.endm

# SPAN_Z -- pix_z = depth, clamped to 0..0xFFFF
	.macro SPAN_Z
	movl span_fix, %eax
	sarl $8, %eax
	js .Lszlo\@
	cmpl $0xFFFF, %eax
	ja .Lszhi\@
.Lszb\@:
	movl %eax, pix_z
	.pushsection .text, 1
.Lszlo\@:
	xorl %eax, %eax
	jmp .Lszb\@
.Lszhi\@:
	movl $0xFFFF, %eax
	jmp .Lszb\@
	.popsection
	.endm

# SPAN_INR i, out -- to \out unless span value i (fixed point) is within
# 0..0xFFFFFF at the first and the last pixel (ecx = pixels - 1)
	.macro SPAN_INR i, out
	movl span_step+\i*4, %eax
	imull %ecx, %eax
	jo \out
	movl span_fix+\i*4, %edx
	cmpl $0xFFFFFF, %edx
	ja \out
	addl %edx, %eax
	jo \out
	cmpl $0xFFFFFF, %eax
	ja \out
	.endm

# SPAN_ST -- s, t, chunk count and pixel address to the next pixel
	.macro SPAN_ST
	movl span_ds, %eax
	addl %eax, pix_s
	movl span_dt, %eax
	addl %eax, pix_t
	decl span_n
	PIX_NEXT
	.endm

# span -- pixels [tri_x, tri_xe) of row tri_y
span:
	pushl %ebx
	fildl tri_y
	fadds f_half			# y
	fildl tri_x
	fadds f_half			# x y
	# fixed-point Z (x256) and R G B A (x65536): start and step
	ATTR_AT A_Z
	fmuls f_256
	fistpl span_fix
	flds tri_ddx+A_Z*4
	fmuls f_256
	fistpl span_step
	.irp i, A_R, A_G, A_B, A_A
	ATTR_AT \i
	fmuls f_65536
	fistpl span_fix+(\i-1)*4
	flds tri_ddx+\i*4
	fmuls f_65536
	fistpl span_step+(\i-1)*4
	.endr
	cmpl $0, span_tex
	je 1f
	ATTR_AT A_SQ
	fstps span_sq
	ATTR_AT A_TQ
	fstps span_tq
	ATTR_AT A_Q
	fstps span_q
	call persp_point		# pix_s/t at the first pixel
1:	fstp %st(0)
	fstp %st(0)
	movl tri_y, %edx
	movl tri_x, %eax
	call pix_at
	movl tri_xe, %ebx		# ebx = pixels left
	subl tri_x, %ebx
	movl $0, span_n			# (no texture: never a chunk)
	cmpl $0, span_tex
	jne 1f
	movl $0x7FFFFFFF, span_n
	# a span whose linear values stay in range at both ends (no 32-bit
	# overflow between) needs no clamps: the bytes are read as they are
1:	leal -1(%ebx), %ecx
	SPAN_INR 0, .Lsp_clamp
	cmpl $0, pp_shd
	je .Lspf_in
	SPAN_INR 1, .Lspx
	SPAN_INR 2, .Lspx
	SPAN_INR 3, .Lspx
	SPAN_INR 4, .Lspx
	jmp .Lspx_in
.Lsp_clamp:
	cmpl $0, pp_shd
	je .Lspx_flat
.Lspx:
	cmpl $0, span_n
	je .Lsp_chunk
.Lsp_chb:
	SPAN_Z
	.irp i, 0, 1, 2, 3		# shade bytes, clamped
	movl span_fix+4+\i*4, %eax
	sarl $16, %eax
	js .Lsp_lo\i
	cmpl $255, %eax
	ja .Lsp_hi\i
.Lsp_b\i:
	movb %al, px+S_SHADE*4+\i
	.endr
	call pp_pixel
	.irp i, 0, 1, 2, 3, 4		# step
	movl span_step+\i*4, %eax
	addl %eax, span_fix+\i*4
	.endr
	SPAN_ST
	decl %ebx
	jnz .Lspx
	popl %ebx
	ret
	.pushsection .text, 1
	.irp i, 0, 1, 2, 3
.Lsp_lo\i:
	xorl %eax, %eax
	jmp .Lsp_b\i
.Lsp_hi\i:
	movl $255, %eax
	jmp .Lsp_b\i
	.endr
.Lsp_chunk:
	call persp_chunk		# next 8 pixels: s/t steps
	jmp .Lsp_chb
.Lspf_chunk:
	call persp_chunk
	jmp .Lspf_chb
	.popsection
.Lspx_in:				# shade, all in range
	cmpl $0, span_n
	je .Lspi_chunk
.Lspi_chb:
	movzwl span_fix+1, %eax		# depth: bits 23:8
	movl %eax, pix_z
	.irp i, 0, 1, 2, 3		# shade: bits 23:16
	movb span_fix+4+\i*4+2, %al
	movb %al, px+S_SHADE*4+\i
	.endr
	call pp_pixel
	.irp i, 0, 1, 2, 3, 4
	movl span_step+\i*4, %eax
	addl %eax, span_fix+\i*4
	.endr
	SPAN_ST
	decl %ebx
	jnz .Lspx_in
	popl %ebx
	ret
.Lspf_in:				# no shade, depth in range
	cmpl $0, span_n
	je .Lspfi_chunk
.Lspfi_chb:
	movzwl span_fix+1, %eax
	movl %eax, pix_z
	call pp_pixel
	movl span_step, %eax
	addl %eax, span_fix
	SPAN_ST
	decl %ebx
	jnz .Lspf_in
	popl %ebx
	ret
	.pushsection .text, 1
.Lspi_chunk:
	call persp_chunk
	jmp .Lspi_chb
.Lspfi_chunk:
	call persp_chunk
	jmp .Lspfi_chb
	.popsection
.Lspx_flat:				# the combiner and blender read no shade
	cmpl $0, span_n
	je .Lspf_chunk
.Lspf_chb:
	SPAN_Z
	call pp_pixel
	movl span_step, %eax
	addl %eax, span_fix
	SPAN_ST
	decl %ebx
	jnz .Lspx_flat
	popl %ebx
	ret

# persp_point -- pix_s/t = (sq/q, tq/q) * 65536 from span_sq/tq/q
persp_point:
	flds span_q
	fld %st(0)
	fabs
	fcomps f_tiny
	fnstsw %ax
	sahf
	jae 1f
	fstp %st(0)
	flds f_tiny
1:	fld1
	fdivp				# 1/q
	flds span_sq
	fmul %st(1), %st
	fmuls f_65536
	fistpl pix_s
	fmuls span_tq
	fmuls f_65536
	fistpl pix_t
	ret

# DIVN -- eax /= span_n, truncating as idiv; a full chunk (8) by shifts
	.macro DIVN
	cmpl $8, span_n
	jne .Ldv\@
	movl %eax, %edx
	sarl $31, %edx
	andl $7, %edx
	addl %edx, %eax
	sarl $3, %eax
.Ldvb\@:
	.pushsection .text, 1
.Ldv\@:
	cltd
	idivl span_n
	jmp .Ldvb\@
	.popsection
	.endm

# persp_chunk -- advance the float accumulators by up to 8 pixels and
# derive linear steps from the current s/t to the s/t at the chunk end.
persp_chunk:				# (ebx = pixels left in the span)
	movl %ebx, %eax
	cmpl $8, %eax
	jbe 1f
	movl $8, %eax
1:	movl %eax, span_n
	movl %eax, tri_f
	pushl pix_s
	pushl pix_t
	fildl tri_f			# n
	flds tri_ddx+A_SQ*4
	fmul %st(1), %st
	fadds span_sq
	fstps span_sq
	flds tri_ddx+A_TQ*4
	fmul %st(1), %st
	fadds span_tq
	fstps span_tq
	flds tri_ddx+A_Q*4
	fmul %st(1), %st
	fadds span_q
	fstps span_q
	fstp %st(0)
	call persp_point		# s/t at the chunk end
	popl %edx			# t start
	popl %eax			# s start
	movl pix_s, %ecx
	subl %eax, %ecx
	movl %eax, pix_s
	pushl %edx
	movl %ecx, %eax
	DIVN
	movl %eax, span_ds
	popl %edx
	movl pix_t, %eax
	subl %edx, %eax
	movl %edx, pix_t
	DIVN
	movl %eax, span_dt
	ret

	.ifdef DEBUG
	.bss
	.globl st_fill, st_rect, st_tri, st_px
st_fill: .space 4
st_rect: .space 4
st_tri:	.space 4
st_px:	.space 4
	.endif
