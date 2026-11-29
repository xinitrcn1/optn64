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
	.globl pp_tile
pp_tile:	.space 4		# tile number for TEXEL0
pp_t0:		.space 4		# tile pointers
pp_t1:		.space 4

	# per-pixel inputs
pix_addr:	.space 4		# guest byte address in the colour image
pix_zi:		.space 4		# index into zbuf
pix_z:		.space 4
pix_s:		.space 4		# 16.16 texels
pix_t:		.space 4
cc_tmp:		.space 4
mem_c:		.space 4

	.text

# ------------------------------------------------------------------ init

	.globl raster_init
raster_init:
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

	movl om_l, %eax
	xorl %ecx, %ecx
	testl $OML_ZCMP, %eax
	setnz %cl
	movl %ecx, pp_zcmp
	testl $OML_ZUPD, %eax
	setnz %cl
	movl %ecx, pp_zupd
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
texel:
	pushl %ebx
	pushl %esi
	pushl %edi
	movl %ecx, %esi
	movzbl T_CMS(%esi), %ebx
	movzbl T_MASKS(%esi), %edi
	pushl T_CLAMPS(%esi)
	call wrap
	popl %ebx			# discard
	xchgl %eax, %edx
	movzbl T_CMT(%esi), %ebx
	movzbl T_MASKT(%esi), %edi
	pushl T_CLAMPT(%esi)
	call wrap
	popl %ebx
	xchgl %eax, %edx		# eax = s, edx = t
	movl %edx, %ebx			# row address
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
	shll $8, %eax
	movb tmem+1(%ecx), %al
	cmpl $3, pp_tlut
	je .Lia16
	movl rgba16_lut(,%eax,4), %eax
	jmp .Ltdone
.Lt16:	leal (%ebx,%eax,2), %ecx
	xorl %edx, %ecx
	andl $0xFFF, %ecx
	movzbl tmem(%ecx), %eax
	shll $8, %eax
	movb tmem+1(%ecx), %al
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

# wrap(eax=coord, ebx=cm, edi=mask, [esp+4]=clamp limit) -> eax
wrap:
	testl $2, %ebx
	jnz 1f
	testl %edi, %edi
	jnz 3f
1:	testl %eax, %eax		# clamp to [0, limit]
	jns 2f
	xorl %eax, %eax
2:	cmpl 4(%esp), %eax
	jle 3f
	movl 4(%esp), %eax
3:	testl %edi, %edi
	jz 5f
	testl $1, %ebx			# mirror on odd repeats
	jz 4f
	btl %edi, %eax
	jnc 4f
	notl %eax
4:	movl %edi, %ecx
	movl $1, %ebx
	shll %cl, %ebx
	decl %ebx
	andl %ebx, %eax
5:	ret

# shiftc(eax=coord 16.16, ecx=shift) -> shifted coord
shiftc:
	cmpl $10, %ecx
	ja 1f
	sarl %cl, %eax
	ret
1:	negl %ecx
	addl $16, %ecx
	shll %cl, %eax
	ret

# tex_sample(ecx=tile, eax=s, edx=t 16.16) -> eax = R,G,B,A
	.bss
ts_tile:	.space 4
ts_s:		.space 4
ts_t:		.space 4
ts_c:		.space 16
	.text
tex_sample:
	pushl %ebx
	movl %ecx, ts_tile
	pushl %edx
	movzbl T_SHIFTS(%ecx), %ecx
	call shiftc
	movl ts_tile, %ecx
	movl T_ULS(%ecx), %ebx
	shll $14, %ebx
	subl %ebx, %eax
	movl %eax, ts_s
	popl %eax
	movzbl T_SHIFTT(%ecx), %ecx
	call shiftc
	movl ts_tile, %ecx
	movl T_ULT(%ecx), %ebx
	shll $14, %ebx
	subl %ebx, %eax
	movl %eax, ts_t
	cmpl $0, pp_filt
	jne .Lbilerp
	movl ts_s, %eax
	sarl $16, %eax
	movl ts_t, %edx
	sarl $16, %edx
	call texel
	popl %ebx
	ret

# N64 3-point filter: the triangle of texels nearer the sample point.
.Lbilerp:
	pushl %esi
	pushl %edi
	movl ts_s, %esi
	sarl $16, %esi			# s0
	movl ts_t, %edi
	sarl $16, %edi			# t0
	movl %esi, %eax
	movl %edi, %edx
	movl ts_tile, %ecx
	call texel
	movl %eax, ts_c			# c00
	leal 1(%esi), %eax
	movl %edi, %edx
	movl ts_tile, %ecx
	call texel
	movl %eax, ts_c+4		# c10
	movl %esi, %eax
	leal 1(%edi), %edx
	movl ts_tile, %ecx
	call texel
	movl %eax, ts_c+8		# c01
	movl ts_s, %ebx
	shrl $11, %ebx
	andl $31, %ebx			# fs
	movl ts_t, %ecx
	shrl $11, %ecx
	andl $31, %ecx			# ft
	leal (%ebx,%ecx), %eax
	cmpl $32, %eax
	jae .Lupper
	# c00 + (c10 - c00) * fs + (c01 - c00) * ft
	movl $ts_c, %esi		# base c00
	movl $ts_c+4, %edi
	movl $ts_c+8, %edx
	jmp .Lmix
.Lupper:
	pushl %ebx
	pushl %ecx
	leal 1(%esi), %eax
	leal 1(%edi), %edx
	movl ts_tile, %ecx
	call texel
	movl %eax, ts_c+12		# c11
	popl %ecx
	popl %ebx
	negl %ebx			# 32 - fs, 32 - ft; base c11
	addl $32, %ebx
	negl %ecx
	addl $32, %ecx
	xchgl %ebx, %ecx		# (c01 - c11)*(32-fs) + (c10 - c11)*(32-ft)
	movl $ts_c+12, %esi
	movl $ts_c+4, %edi		# weighted by ebx = 32-ft
	movl $ts_c+8, %edx		# weighted by ecx = 32-fs
	xchgl %ebx, %ecx
	xchgl %edi, %edx
.Lmix:	# result = base + (P - base)*ebx/32 + (Q - base)*ecx/32, P=(edi) Q=(edx)
	pushl %ebp
	xorl %ebp, %ebp			# channel
	subl $4, %esp
1:	movzbl (%esi,%ebp), %eax
	pushl %eax
	movzbl (%edi,%ebp), %eax
	subl (%esp), %eax
	imull %ebx, %eax
	pushl %eax
	movzbl (%edx,%ebp), %eax
	subl 4(%esp), %eax
	imull %ecx, %eax
	addl (%esp), %eax
	sarl $5, %eax
	addl 4(%esp), %eax
	addl $8, %esp
	movb %al, (%esp,%ebp)
	incl %ebp
	cmpl $4, %ebp
	jb 1b
	popl %eax
	popl %ebp
	popl %edi
	popl %esi
	popl %ebx
	ret

# ------------------------------------------------------------------ combiner

# cc_eval(esi=&pp_cc[8 pointers]) -- COMB = (A-B)*C+D per channel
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
	jns 1f
	xorl %eax, %eax
1:	cmpl $255, %eax
	jbe 2f
	movl $255, %eax
2:	movb %al, cc_tmp+\ch
	.endm

cc_eval:
	CCCH 0, 0
	CCCH 1, 0
	CCCH 2, 0
	CCCH 3, 16
	movl cc_tmp, %eax
	movl %eax, px+S_COMB*4
	shrl $24, %eax
	imull $0x01010101, %eax
	movl %eax, px+S_CMBA*4
	ret

# ------------------------------------------------------------------ blender

# blend(esi=&pp_bl cycle, eax=input colour) -> eax
	.bss
bl_in:	.space 4
bl_out:	.space 4
	.text
blend:
	pushl %ebx
	pushl %edi
	movl %eax, bl_in
	movl (%esi), %eax		# P
	call bl_color
	movl %eax, %ebx
	movl 8(%esi), %eax		# M
	call bl_color
	movl %eax, %edi
	movl 4(%esi), %eax		# A
	testl %eax, %eax
	jne 1f
	movzbl px+S_COMB*4+3, %ecx
	jmp 4f
1:	cmpl $1, %eax
	jne 2f
	movzbl fog_c+3, %ecx
	jmp 4f
2:	cmpl $2, %eax
	jne 3f
	movzbl px+S_SHADE*4+3, %ecx
	jmp 4f
3:	xorl %ecx, %ecx
4:	movl 12(%esi), %eax		# B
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
8:	leal (%ecx,%edx), %eax		# a + b
	testl %eax, %eax
	jnz 9f
	movl %ebx, %eax			# nothing weighted: P
	jmp .Lbldone
9:	pushl %ebp
	pushl %eax			# (%esp) = a+b
	xorl %ebp, %ebp
10:	pushl %edx
	movl %ebx, %eax
	pushl %ecx
	movl %ebp, %ecx
	shll $3, %ecx
	shrl %cl, %eax
	andl $0xFF, %eax
	popl %ecx
	imull %ecx, %eax		# P*a
	pushl %eax
	movl %edi, %eax
	pushl %ecx
	movl %ebp, %ecx
	shll $3, %ecx
	shrl %cl, %eax
	andl $0xFF, %eax
	popl %ecx
	imull 4(%esp), %eax		# M*b
	addl (%esp), %eax
	addl $4, %esp
	xorl %edx, %edx
	divl 4(%esp)
	popl %edx
	movb %al, bl_out(%ebp)
	incl %ebp
	cmpl $3, %ebp
	jb 10b
	popl %eax
	popl %ebp
	movl bl_out, %eax
	andl $0x00FFFFFF, %eax
	movl bl_in, %ecx		# alpha passes through
	andl $0xFF000000, %ecx
	orl %ecx, %eax
.Lbldone:
	popl %edi
	popl %ebx
	ret

# bl_color(eax=selector) -> eax = colour (0 input, 1 memory, 2 blend, 3 fog)
bl_color:
	testl %eax, %eax
	jne 1f
	movl bl_in, %eax
	ret
1:	cmpl $1, %eax
	jne 2f
	movl mem_c, %eax
	ret
2:	cmpl $2, %eax
	jne 3f
	movl blend_c, %eax
	ret
3:	movl fog_c, %eax
	ret

# ------------------------------------------------------------------ framebuffer

# fb_read() -> eax = colour at pix_addr (R,G,B,A)
fb_read:
	movl pix_addr, %eax
	cmpl $3, cimg_size
	je 1f
	xorl $2, %eax
	andl $RDRAM_MASK, %eax
	movzwl rdram(%eax), %eax
	movl rgba16_lut(,%eax,4), %eax
	ret
1:	andl $RDRAM_MASK & ~3, %eax
	movl rdram(%eax), %eax		# R<<24|G<<16|B<<8|A
	bswapl %eax
	ret

# fb_write(eax=R,G,B,A)
fb_write:
	.ifdef DEBUG
	incl st_px
	.endif
	cmpl $3, cimg_size
	je 1f
	movl %eax, %edx			# RGBA5551, coverage bit set
	shrl $3, %edx
	andl $31, %edx
	shll $11, %edx
	movl %eax, %ecx
	shrl $11, %ecx
	andl $31, %ecx
	shll $6, %ecx
	orl %ecx, %edx
	movl %eax, %ecx
	shrl $19, %ecx
	andl $31, %ecx
	addl %ecx, %ecx
	orl %ecx, %edx
	orl $1, %edx
	movl pix_addr, %eax
	xorl $2, %eax
	andl $RDRAM_MASK, %eax
	movw %dx, rdram(%eax)
	ret
1:	bswapl %eax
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
	movl pix_z, %eax
	cmpl $0, pp_zprim
	je 2f
	movl prim_z, %eax
2:	movl pix_zi, %ecx
	movzwl zbuf(,%ecx,2), %edx
	cmpl $0, pp_zdecal
	je 3f
	addl $DECAL_BIAS, %edx
3:	cmpl %edx, %eax
	ja .Lreject
1:	cmpl $0, pp_tex0
	je 4f
	movl pp_t0, %ecx
	movl pix_s, %eax
	movl pix_t, %edx
	call tex_sample
	movl %eax, px+S_T0*4
	shrl $24, %eax
	imull $0x01010101, %eax
	movl %eax, px+S_T0A*4
4:	cmpl $0, pp_tex1
	je 5f
	movl pp_t1, %ecx
	movl pix_s, %eax
	movl pix_t, %edx
	call tex_sample
	movl %eax, px+S_T1*4
	shrl $24, %eax
	imull $0x01010101, %eax
	movl %eax, px+S_T1A*4
5:	movzbl px+S_SHADE*4+3, %eax
	imull $0x01010101, %eax
	movl %eax, px+S_SHADEA*4
	pushl %esi
	movl $pp_cc, %esi
	call cc_eval
	cmpl $0, pp_two
	je 6f
	movl $pp_cc+32, %esi
	call cc_eval
6:	movzbl px+S_COMB*4+3, %eax	# alpha compare / alpha as coverage
	cmpl $0, pp_acmp
	je 7f
	movzbl blend_c+3, %edx
	cmpl %edx, %eax
	jb .Lreject_esi
	testl %eax, %eax
	jz .Lreject_esi
7:	movl $0, pp_cvgmix
	.ifdef DEBUG
	testl $GFXDBG_NOCVG, gfx_dbg_flags
	jnz 8f
	.endif
	cmpl $0, pp_cvgsel		# alpha-derived coverage without FORCE_BL:
	je 8f				# no coverage -> nothing written, partial
	cmpl $0, pp_force		# coverage -> edge blend with memory
	jne 8f
	cmpl $8, %eax
	jb .Lreject_esi
	cmpl $248, %eax
	jae 8f
	movl $1, pp_cvgmix
	call fb_read
	movl %eax, mem_c
8:	cmpl $0, pp_memrd
	je 9f
	call fb_read
	movl %eax, mem_c
9:	movl px+S_COMB*4, %eax		# blender
	.ifdef DEBUG
	testl $GFXDBG_NOBLEND, gfx_dbg_flags
	jnz 11f
	.endif
	cmpl $0, pp_two
	je 10f
	movl $pp_bl, %esi		# 2-cycle: first blend always (fog)
	call blend
	cmpl $0, pp_force
	je 11f
	movl $pp_bl+16, %esi
	call blend
	jmp 11f
10:	cmpl $0, pp_force
	je 11f
	movl $pp_bl, %esi
	call blend
11:	cmpl $0, pp_cvgmix
	je 13f
	movl $bl_cvgmix, %esi		# IN * a + MEM * (1 - a)
	call blend
13:	popl %esi
	call fb_write
	cmpl $0, pp_zupd
	je .Lreject
	movl pix_z, %eax
	cmpl $0, pp_zprim
	je 12f
	movl prim_z, %eax
12:	movl pix_zi, %ecx
	movw %ax, zbuf(,%ecx,2)
.Lreject:
	ret
.Lreject_esi:
	popl %esi
	ret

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
2:	movl rc_y0, %ebp
3:	cmpl rc_y1, %ebp
	jge 9f
	movl rc_x0, %ebx
4:	cmpl rc_x1, %ebx
	jge 8f
	movl %ebx, %eax
	movl %ebp, %edx
	call pix_at
	movl fill_color, %eax
	cmpl $3, cimg_size
	je 6f
	testl $1, %ebx			# 16 bpp: even x takes the high half
	jnz 5f
	shrl $16, %eax
5:	movl pix_addr, %edx
	xorl $2, %edx
	andl $RDRAM_MASK, %edx
	movw %ax, rdram(%edx)
	jmp 7f
6:	movl pix_addr, %edx
	andl $RDRAM_MASK & ~3, %edx
	movl %eax, rdram(%edx)
7:	incl %ebx
	jmp 4b
8:	incl %ebp
	jmp 3b
9:	popl %ebp
	popl %edi
	popl %esi
	popl %ebx
	ret
.Lfr_shaded:				# 1/2-cycle fill: full pipeline, no shade
	movl $0, px+S_SHADE*4
	movl $0, pix_s
	movl $0, pix_t
	movl prim_z, %eax
	movl %eax, pix_z
	movl rc_y0, %ebp
1:	cmpl rc_y1, %ebp
	jge 9b
	movl rc_x0, %ebx
2:	cmpl rc_x1, %ebx
	jge 3f
	movl %ebx, %eax
	movl %ebp, %edx
	call pix_at
	call pp_pixel
	incl %ebx
	jmp 2b
3:	incl %ebp
	jmp 1b

clear_zrect:
	pushl %ebx
	pushl %ebp
	movl rc_y0, %ebp
1:	cmpl rc_y1, %ebp
	jge 3f
	movl rc_x0, %ebx
2:	cmpl rc_x1, %ebx
	jge 4f
	movl %ebp, %eax
	imull cimg_w, %eax
	addl %ebx, %eax
	movw $0xFFFF, zbuf(,%eax,2)
	incl %ebx
	jmp 2b
4:	incl %ebp
	jmp 1b
3:	popl %ebp
	popl %ebx
	ret

# raster_texrect([esp+4]=uly, ulx, lry, lrx (10.2), tile, flip)
	.bss
tr_s:	.space 4			# 16.16 at the rectangle's first pixel
tr_t:	.space 4
tr_ds:	.space 4
tr_dt:	.space 4
tr_x0:	.space 4			# unclipped origin, pixels
tr_y0:	.space 4
tr_flip: .space 4
	.text
	.globl raster_texrect
raster_texrect:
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
	movl rc_y0, %ebp
.Ltr_row:
	cmpl rc_y1, %ebp
	jge .Ltr_done
	movl rc_x0, %ebx
.Ltr_pix:
	cmpl rc_x1, %ebx
	jge .Ltr_next
	movl %ebx, %eax			# along x / along y offsets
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
	movl %ebx, %eax
	movl %ebp, %edx
	call pix_at
	cmpl $2, pp_cycle
	jne 4f
	movl pp_t0, %ecx		# copy: texel straight to memory
	movl pix_s, %eax
	sarl $16, %eax
	movl pix_t, %edx
	sarl $16, %edx
	call texel_wrapped
	cmpl $0, pp_acmp
	je 5f
	testl $0xFF000000, %eax
	jz 6f
5:	call fb_write
	jmp 6f
4:	call pp_pixel
6:	incl %ebx
	jmp .Ltr_pix
.Ltr_next:
	incl %ebp
	jmp .Ltr_row
.Ltr_done:
	popl %ebp
	popl %edi
	popl %esi
	popl %ebx
	ret

# texel_wrapped(ecx=tile, eax=s, edx=t texel ints, absolute) -> colour
texel_wrapped:
	pushl %ebx
	movl T_ULS(%ecx), %ebx
	shrl $2, %ebx
	subl %ebx, %eax
	movl T_ULT(%ecx), %ebx
	shrl $2, %ebx
	subl %ebx, %edx
	popl %ebx
	jmp texel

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
span_s:		.space 4		# fixed 16.16
span_t:		.space 4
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

	movl pp_tex0, %eax
	orl pp_tex1, %eax
	movl %eax, span_tex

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
	call persp_point		# span_s/t at the first pixel
1:	fstp %st(0)
	fstp %st(0)
	movl tri_y, %edx
	movl tri_x, %eax
	call pix_at
	movl $0, span_n
.Lspx:
	movl tri_x, %eax
	cmpl tri_xe, %eax
	jge .Lspan_end
	cmpl $0, span_tex
	je 2f
	cmpl $0, span_n
	jne 2f
	call persp_chunk		# next 8 pixels: s/t steps
2:	movl span_fix, %eax		# depth
	sarl $8, %eax
	jns 3f
	xorl %eax, %eax
3:	cmpl $0xFFFF, %eax
	jbe 4f
	movl $0xFFFF, %eax
4:	movl %eax, pix_z
	xorl %ebx, %ebx			# shade bytes, clamped
5:	movl span_fix+4(,%ebx,4), %eax
	sarl $16, %eax
	jns 6f
	xorl %eax, %eax
6:	cmpl $255, %eax
	jbe 7f
	movl $255, %eax
7:	movb %al, px+S_SHADE*4(%ebx)
	incl %ebx
	cmpl $4, %ebx
	jb 5b
	movl span_s, %eax
	movl %eax, pix_s
	movl span_t, %eax
	movl %eax, pix_t
	call pp_pixel
	xorl %ebx, %ebx			# step
8:	movl span_step(,%ebx,4), %eax
	addl %eax, span_fix(,%ebx,4)
	incl %ebx
	cmpl $5, %ebx
	jb 8b
	movl span_ds, %eax
	addl %eax, span_s
	movl span_dt, %eax
	addl %eax, span_t
	decl span_n
	incl tri_x
	movl cimg_size, %ecx		# next pixel
	decl %ecx
	movl $1, %eax
	shll %cl, %eax
	addl %eax, pix_addr
	incl pix_zi
	jmp .Lspx
.Lspan_end:
	popl %ebx
	ret

# persp_point -- span_s/t = (sq/q, tq/q) * 65536 from span_sq/tq/q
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
	fistpl span_s
	fmuls span_tq
	fmuls f_65536
	fistpl span_t
	ret

# persp_chunk -- advance the float accumulators by up to 8 pixels and
# derive linear steps from the current s/t to the s/t at the chunk end.
persp_chunk:
	movl tri_xe, %eax
	subl tri_x, %eax
	cmpl $8, %eax
	jbe 1f
	movl $8, %eax
1:	movl %eax, span_n
	movl %eax, tri_f
	pushl span_s
	pushl span_t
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
	movl span_s, %ecx
	subl %eax, %ecx
	movl %eax, span_s
	pushl %edx
	movl %ecx, %eax
	cltd
	idivl span_n
	movl %eax, span_ds
	popl %edx
	movl span_t, %eax
	subl %edx, %eax
	movl %edx, span_t
	cltd
	idivl span_n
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
