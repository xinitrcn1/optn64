# optn64 LLE core: the RDP pixel pipeline (1-cycle mode, untextured).
#
# A port of angrylion-rdp-plus (github.com/ata4/angrylion-rdp-plus,
# n64video/rdp: combiner.c, blender.c, coverage.c, dither.c, zbuffer.c,
# fbuffer.c, rasterizer.c render_spans_1cycle_notex), which reproduces
# the hardware bit for bit; function names follow it.  The edge walker
# (dp.s) leaves per-line spans: x range, coverage edges and the shade/z
# attributes at the line's start.

	.include "defs.inc"
	.include "lle.inc"

	.section .rodata
	.include "rdptab.inc"
	.text

	.macro COLOR name
\name:	.long 0, 0, 0, 0		# r, g, b, a
	.endm

	.data
	.balign 4
	.globl c_prim, c_env, c_blend, c_fog
	COLOR c_combined
	COLOR c_texel0
	COLOR c_texel1
	COLOR c_prim
	COLOR c_shade
	COLOR c_env
	COLOR c_pixel
	COLOR c_memory
	COLOR c_blend
	COLOR c_fog
	COLOR c_invpix
	COLOR c_blended
v_one:		.long 0x100
v_zero:		.long 0
v_noise:	.long 0
v_k4:		.long 0
v_k5:		.long 0
v_lodf:		.long 0
v_plodf:	.long 0
v_bshade:	.long 0			# blender shade alpha
v_bone:		.long 0xFF		# blender "one"
key_center:	.long 0, 0, 0
key_scale:	.long 0, 0, 0
key_width:	.long 0, 0, 0
	.globl prim_z, prim_dz, zb_addr, rseed
prim_z:		.long 0
prim_dz:	.long 0
zb_addr:	.long 0
rseed:		.long 0
# combiner inputs per cycle: pointers [0], [1]
cc_sa_r:	.long v_one, v_one
cc_sa_g:	.long v_one, v_one
cc_sa_b:	.long v_one, v_one
cc_sb_r:	.long v_one, v_one
cc_sb_g:	.long v_one, v_one
cc_sb_b:	.long v_one, v_one
cc_mul_r:	.long v_one, v_one
cc_mul_g:	.long v_one, v_one
cc_mul_b:	.long v_one, v_one
cc_add_r:	.long v_one, v_one
cc_add_g:	.long v_one, v_one
cc_add_b:	.long v_one, v_one
cc_asa:		.long v_one, v_one
cc_asb:		.long v_one, v_one
cc_amul:	.long v_one, v_one
cc_aadd:	.long v_one, v_one
# blender inputs per cycle
bl_1a_r:	.long c_pixel, c_pixel
bl_1a_g:	.long c_pixel+4, c_pixel+4
bl_1a_b:	.long c_pixel+8, c_pixel+8
bl_1b_a:	.long c_pixel+12, c_pixel+12
bl_2a_r:	.long c_pixel, c_pixel
bl_2a_g:	.long c_pixel+4, c_pixel+4
bl_2a_b:	.long c_pixel+8, c_pixel+8
bl_2b_a:	.long c_invpix+12, c_invpix+12
	.bss
	.balign 4
# decoded other modes
om_cycle:	.space 4
om_key_en:	.space 4
om_rgbdsel:	.space 4
om_adsel:	.space 4
om_force_blend:	.space 4
om_acvgsel:	.space 4
om_cvgxa:	.space 4
om_zmode:	.space 4
om_cvgdest:	.space 4
om_coloroncvg:	.space 4
om_imgread:	.space 4
om_zupd:	.space 4
om_zcmp:	.space 4
om_aa:		.space 4
om_zsrc:	.space 4
om_dithalpha:	.space 4
om_acmp:	.space 4
	.globl om_stale
om_stale:	.space 4
f_preject1:	.space 4		# deduced (angrylion deduce_derivatives)
f_realbl:	.space 4
f_rgbadith:	.space 4
f_ditherlvl:	.space 4
blshifta:	.space 4
blshiftb:	.space 4
	.text

# ------------------------------------------------------------------ commands

	.macro LO_FIELD dst, shift, mask
	movl om_lo, %eax
	shrl $\shift, %eax
	andl $\mask, %eax
	movl %eax, \dst
	.endm

# om_decode -- after SET_OTHER_MODES (dp.s keeps om_hi/om_lo)
	.globl om_decode
om_decode:
	movl om_hi, %eax
	movl %eax, %edx
	shrl $20, %edx
	andl $3, %edx
	movl %edx, om_cycle
	movl %eax, %edx
	shrl $8, %edx
	andl $1, %edx
	movl %edx, om_key_en
	movl %eax, %edx
	shrl $6, %edx
	andl $3, %edx
	movl %edx, om_rgbdsel
	shrl $4, %eax
	andl $3, %eax
	movl %eax, om_adsel
	LO_FIELD om_force_blend, 14, 1
	LO_FIELD om_acvgsel, 13, 1
	LO_FIELD om_cvgxa, 12, 1
	LO_FIELD om_zmode, 10, 3
	LO_FIELD om_cvgdest, 8, 3
	LO_FIELD om_coloroncvg, 7, 1
	LO_FIELD om_imgread, 6, 1
	LO_FIELD om_zupd, 5, 1
	LO_FIELD om_zcmp, 4, 1
	LO_FIELD om_aa, 3, 1
	LO_FIELD om_zsrc, 2, 1
	LO_FIELD om_dithalpha, 1, 1
	LO_FIELD om_acmp, 0, 1
	pushl %ebx
	movl om_lo, %ebx
	xorl %ecx, %ecx			# cycle 0: 1a/1b from m1a_0/m1b_0 (bits
	movl %ebx, %eax			# 31:30, 27:26), 2a/2b from m2a_0/m2b_0
	shrl $30, %eax			# (23:22, 19:18); cycle 1 two bits lower
	movl %ebx, %edx
	shrl $26, %edx
	call bl_set1
	movl %ebx, %eax
	shrl $22, %eax
	movl %ebx, %edx
	shrl $18, %edx
	call bl_set2
	movl $1, %ecx
	movl %ebx, %eax
	shrl $28, %eax
	movl %ebx, %edx
	shrl $24, %edx
	call bl_set1
	movl %ebx, %eax
	shrl $20, %eax
	movl %ebx, %edx
	shrl $16, %edx
	call bl_set2
	popl %ebx
	movl $1, om_stale
	ret
bl_rgb:					# eax = a, ecx = cycle -> edx = color
	andl $3, %eax
	movl bl_rgb_tab(,%eax,4), %edx
	testl %eax, %eax
	jnz 1f
	testl %ecx, %ecx
	jz 1f
	movl $c_blended, %edx		# a = 0 in cycle 1: the blended color
1:	ret
bl_set1:				# eax = a, edx = b (which 0)
	pushl %edx
	call bl_rgb
	movl %edx, bl_1a_r(,%ecx,4)
	addl $4, %edx
	movl %edx, bl_1a_g(,%ecx,4)
	addl $4, %edx
	movl %edx, bl_1a_b(,%ecx,4)
	popl %edx
	andl $3, %edx
	movl bl_a0_tab(,%edx,4), %edx
	movl %edx, bl_1b_a(,%ecx,4)
	ret
bl_set2:				# (which 1)
	pushl %edx
	call bl_rgb
	movl %edx, bl_2a_r(,%ecx,4)
	addl $4, %edx
	movl %edx, bl_2a_g(,%ecx,4)
	addl $4, %edx
	movl %edx, bl_2a_b(,%ecx,4)
	popl %edx
	andl $3, %edx
	movl bl_a1_tab(,%edx,4), %edx
	movl %edx, bl_2b_a(,%ecx,4)
	ret
	.section .rodata
	.balign 4
bl_rgb_tab:	.long c_pixel, c_memory, c_blend, c_fog
bl_a0_tab:	.long c_pixel+12, c_fog+12, v_bshade, v_zero
bl_a1_tab:	.long c_invpix+12, c_memory+12, v_bone, v_zero
	.text

# SET_COMBINE (cmd_buf words 0/1)
	.macro CCSET tab, field, cyc, word, shift, mask, r, g, b
	movl cmd_buf+4*\word, %eax
	shrl $\shift, %eax
	andl $\mask, %eax
	leal (%eax,%eax,2), %eax
	movl \tab(,%eax,4), %edx
	movl %edx, \r+4*\cyc
	movl \tab+4(,%eax,4), %edx
	movl %edx, \g+4*\cyc
	movl \tab+8(,%eax,4), %edx
	movl %edx, \b+4*\cyc
	.endm
	.macro CCSETA tab, cyc, word, shift, dst
	movl cmd_buf+4*\word, %eax
	shrl $\shift, %eax
	andl $7, %eax
	movl \tab(,%eax,4), %edx
	movl %edx, \dst+4*\cyc
	.endm
	.globl c_combine
c_combine:
	CCSET suba_tab, 0, 0, 0, 20, 15, cc_sa_r, cc_sa_g, cc_sa_b
	CCSET mul_tab, 0, 0, 0, 15, 31, cc_mul_r, cc_mul_g, cc_mul_b
	CCSETA asub_tab, 0, 0, 12, cc_asa
	CCSETA amul_tab, 0, 0, 9, cc_amul
	CCSET suba_tab, 0, 1, 0, 5, 15, cc_sa_r, cc_sa_g, cc_sa_b
	CCSET mul_tab, 0, 1, 0, 0, 31, cc_mul_r, cc_mul_g, cc_mul_b
	CCSET subb_tab, 0, 0, 1, 28, 15, cc_sb_r, cc_sb_g, cc_sb_b
	CCSET subb_tab, 0, 1, 1, 24, 15, cc_sb_r, cc_sb_g, cc_sb_b
	CCSETA asub_tab, 1, 1, 21, cc_asa
	CCSETA amul_tab, 1, 1, 18, cc_amul
	CCSET add_tab, 0, 0, 1, 15, 7, cc_add_r, cc_add_g, cc_add_b
	CCSETA asub_tab, 0, 1, 12, cc_asb
	CCSETA asub_tab, 0, 1, 9, cc_aadd
	CCSET add_tab, 0, 1, 1, 6, 7, cc_add_r, cc_add_g, cc_add_b
	CCSETA asub_tab, 1, 1, 3, cc_asb
	CCSETA asub_tab, 1, 1, 0, cc_aadd
	movl $1, om_stale
	ret

	.macro RGB3 c
	.long \c, \c+4, \c+8
	.endm
	.macro AAA c
	.long \c, \c, \c
	.endm
	.section .rodata
	.balign 4
suba_tab:
	RGB3 c_combined
	RGB3 c_texel0
	RGB3 c_texel1
	RGB3 c_prim
	RGB3 c_shade
	RGB3 c_env
	AAA v_one
	AAA v_noise
	.rept 8
	AAA v_zero
	.endr
subb_tab:
	RGB3 c_combined
	RGB3 c_texel0
	RGB3 c_texel1
	RGB3 c_prim
	RGB3 c_shade
	RGB3 c_env
	RGB3 key_center
	AAA v_k4
	.rept 8
	AAA v_zero
	.endr
mul_tab:
	RGB3 c_combined
	RGB3 c_texel0
	RGB3 c_texel1
	RGB3 c_prim
	RGB3 c_shade
	RGB3 c_env
	RGB3 key_scale
	AAA c_combined+12
	AAA c_texel0+12
	AAA c_texel1+12
	AAA c_prim+12
	AAA c_shade+12
	AAA c_env+12
	AAA v_lodf
	AAA v_plodf
	AAA v_k5
	.rept 16
	AAA v_zero
	.endr
add_tab:
	RGB3 c_combined
	RGB3 c_texel0
	RGB3 c_texel1
	RGB3 c_prim
	RGB3 c_shade
	RGB3 c_env
	AAA v_one
	AAA v_zero
asub_tab:
	.long c_combined+12, c_texel0+12, c_texel1+12, c_prim+12
	.long c_shade+12, c_env+12, v_one, v_zero
amul_tab:
	.long v_lodf, c_texel0+12, c_texel1+12, c_prim+12
	.long c_shade+12, c_env+12, v_plodf, v_zero
	.text

# colors: cmd_buf+4 = RGBA32
	.macro SETCOLOR name, c
	.globl \name
\name:	movl cmd_buf+4, %eax
	movl %eax, %edx
	shrl $24, %edx
	movl %edx, \c
	movl %eax, %edx
	shrl $16, %edx
	andl $0xFF, %edx
	movl %edx, \c+4
	movl %eax, %edx
	shrl $8, %edx
	andl $0xFF, %edx
	movl %edx, \c+8
	andl $0xFF, %eax
	movl %eax, \c+12
	ret
	.endm
	SETCOLOR c_env_color, c_env
	SETCOLOR c_blend_color, c_blend
	SETCOLOR c_fog_color, c_fog
	.globl c_prim_color
c_prim_color:
	movl cmd_buf, %eax
	andl $0xFF, %eax
	movl %eax, v_plodf
	jmp c_prim_color2
	SETCOLOR c_prim_color2, c_prim
	.globl c_prim_depth, c_mask_image, c_key_r, c_key_gb, c_convert
c_prim_depth:
	movl cmd_buf+4, %eax
	movl %eax, %edx
	andl $0x7FFF0000, %eax
	movl %eax, prim_z
	andl $0xFFFF, %edx
	movl %edx, prim_dz
	ret
c_mask_image:
	movl cmd_buf+4, %eax
	andl $0x00FFFFFF, %eax
	movl %eax, zb_addr
	ret
c_key_r:
	movl cmd_buf+4, %eax
	movl %eax, %edx
	shrl $16, %edx
	andl $0xFFF, %edx
	movl %edx, key_width
	movl %eax, %edx
	shrl $8, %edx
	andl $0xFF, %edx
	movl %edx, key_center
	andl $0xFF, %eax
	movl %eax, key_scale
	ret
c_key_gb:
	movl cmd_buf, %eax
	movl %eax, %edx
	shrl $12, %edx
	andl $0xFFF, %edx
	movl %edx, key_width+4
	andl $0xFFF, %eax
	movl %eax, key_width+8
	movl cmd_buf+4, %eax
	movl %eax, %edx
	shrl $24, %edx
	movl %edx, key_center+4
	movl %eax, %edx
	shrl $16, %edx
	andl $0xFF, %edx
	movl %edx, key_scale+4
	movl %eax, %edx
	shrl $8, %edx
	andl $0xFF, %edx
	movl %edx, key_center+8
	andl $0xFF, %eax
	movl %eax, key_scale+8
	ret
c_convert:
	movl cmd_buf+4, %eax
	movl %eax, %edx
	shrl $9, %edx
	andl $0x1FF, %edx
	movl %edx, v_k4
	andl $0x1FF, %eax
	movl %eax, v_k5
	ret

# deduce -- the derived mode flags (angrylion deduce_derivatives, the
# parts the untextured paths use)
	.globl rdp_deduce
rdp_deduce:
	cmpl $0, om_stale
	je 9f
	movl $0, om_stale
	xorl %eax, %eax			# partial reject (1 cycle)
	cmpl $c_invpix+12, bl_2b_a
	jne 1f
	cmpl $c_pixel+12, bl_1b_a
	jne 1f
	incl %eax
1:	movl %eax, f_preject1
	xorl %eax, %eax			# real blender shifters
	cmpl $1, om_cycle
	jne 2f
	cmpl $c_memory+12, bl_2b_a
	jne 3f
	incl %eax
	jmp 3f
2:	cmpl $2, om_cycle
	jne 3f
	cmpl $c_memory+12, bl_2b_a+4
	jne 3f
	incl %eax
3:	movl %eax, f_realbl
	movl om_rgbdsel, %eax
	shll $2, %eax
	orl om_adsel, %eax
	movl %eax, f_rgbadith
	xorl %edx, %edx			# dither level
	cmpl $2, om_adsel
	je 6f
	cmpl $1, om_cycle
	jne 4f
	cmpl $v_noise, cc_sa_r+4
	je 6f
	jmp 5f
4:	cmpl $2, om_cycle
	jne 5f
	cmpl $v_noise, cc_sa_r
	je 6f
	cmpl $v_noise, cc_sa_r+4
	je 6f
5:	incl %edx
	cmpl $0xF, f_rgbadith
	jne 6f
	incl %edx
6:	movl %edx, f_ditherlvl
9:	ret

# ------------------------------------------------------------------ helpers

irand:					# -> eax (angrylion irand)
	movl rseed, %eax
	imull $0x343FD, %eax
	addl $0x269EC3, %eax
	movl %eax, rseed
	shrl $16, %eax
	andl $0x7FFF, %eax
	ret
	.macro CLAMP9 reg		# special_9bit_clamptable[reg & 0x1FF]
	andl $0x1FF, \reg
	testl $0x100, \reg
	jz 101f
	testl $0x080, \reg
	jnz 102f
	movl $0xFF, \reg		# 0x100..0x17F: 255
	jmp 101f
102:	xorl \reg, \reg			# 0x180..0x1FF: 0
101:	andl $0xFF, \reg
	.endm
ext9:					# eax -> special_9bit_exttable[eax & 0x1FF]
	andl $0x1FF, %eax
	movl %eax, %edx
	andl $0x180, %edx
	cmpl $0x180, %edx
	jne 1f
	orl $0xFFFFFE00, %eax
1:	ret

# color_combiner_equation(esi = &[a, b, c, d] pointers) -> eax
cc_eq:
	movl (%esi), %eax
	movl (%eax), %eax
	call ext9
	pushl %eax
	movl 4(%esi), %eax
	movl (%eax), %eax
	call ext9
	subl %eax, (%esp)
	movl 8(%esi), %eax		# c = SIGNF(c, 9)
	movl (%eax), %eax
	testl $0x100, %eax
	jz 1f
	orl $0xFFFFFF00, %eax
1:	imull (%esp), %eax
	movl %eax, (%esp)
	movl 12(%esi), %eax
	movl (%eax), %eax
	call ext9
	shll $8, %eax
	addl (%esp), %eax
	addl $0x80, %eax
	addl $4, %esp
	ret

	.bss
cc_args:	.space 16
	.text
	.macro CCARGS sa, sb, mul, add, cyc
	movl \sa+4*\cyc, %eax
	movl %eax, cc_args
	movl \sb+4*\cyc, %eax
	movl %eax, cc_args+4
	movl \mul+4*\cyc, %eax
	movl %eax, cc_args+8
	movl \add+4*\cyc, %eax
	movl %eax, cc_args+12
	.endm

# combiner channel (cycle 1 inputs): mul == zero -> ((ext(add) << 8) + 0x80)
	.macro CCRGB sa, sb, mul, add, dst
	CCARGS \sa, \sb, \mul, \add, 1
	cmpl $v_zero, cc_args+8
	je 103f
	movl $cc_args, %esi
	call cc_eq
	jmp 104f
103:	movl cc_args+12, %eax
	movl (%eax), %eax
	call ext9
	shll $8, %eax
	addl $0x80, %eax
104:	andl $0x1FFFF, %eax
	movl %eax, \dst
	.endm

# combiner_1cycle(adith in ebp) ; cvg in px_cvg
combiner_1cycle:
	pushl %esi
	cmpl $0, om_key_en		# chroma key bypass
	je 1f
	movl cc_sa_r+4, %eax
	movl (%eax), %eax
	movl %eax, chroma_r
	movl cc_sa_g+4, %eax
	movl (%eax), %eax
	movl %eax, chroma_g
	movl cc_sa_b+4, %eax
	movl (%eax), %eax
	movl %eax, chroma_b
1:	CCRGB cc_sa_r, cc_sb_r, cc_mul_r, cc_add_r, c_combined
	CCRGB cc_sa_g, cc_sb_g, cc_mul_g, cc_add_g, c_combined+4
	CCRGB cc_sa_b, cc_sb_b, cc_mul_b, cc_add_b, c_combined+8
	CCARGS cc_asa, cc_asb, cc_amul, cc_aadd, 1	# alpha
	cmpl $v_zero, cc_args+8
	je 2f
	movl $cc_args, %esi
	call cc_eq
	sarl $8, %eax
	andl $0x1FF, %eax
	jmp 3f
2:	movl cc_args+12, %eax
	movl (%eax), %eax
	call ext9
	andl $0x1FF, %eax
3:	movl %eax, c_combined+12
	CLAMP9 %eax			# pixel alpha
	cmpl $0xFF, %eax
	jne 4f
	movl $0x100, %eax
4:	movl %eax, c_pixel+12
	cmpl $0, om_key_en
	jne 5f
	movl c_combined, %eax		# no key: rgb from combined >> 8
	sarl $8, %eax
	movl %eax, c_combined
	CLAMP9 %eax
	movl %eax, c_pixel
	movl c_combined+4, %eax
	sarl $8, %eax
	movl %eax, c_combined+4
	CLAMP9 %eax
	movl %eax, c_pixel+4
	movl c_combined+8, %eax
	sarl $8, %eax
	movl %eax, c_combined+8
	CLAMP9 %eax
	movl %eax, c_pixel+8
	jmp 6f
5:	call chroma_key_min
	movl %eax, keyalpha
	movl chroma_r, %eax
	CLAMP9 %eax
	movl %eax, c_pixel
	movl chroma_g, %eax
	CLAMP9 %eax
	movl %eax, c_pixel+4
	movl chroma_b, %eax
	CLAMP9 %eax
	movl %eax, c_pixel+8
	sarl $8, c_combined
	sarl $8, c_combined+4
	sarl $8, c_combined+8
6:	cmpl $0, om_cvgxa		# coverage times alpha
	je 7f
	movl c_pixel+12, %eax
	imull px_cvg, %eax
	addl $4, %eax
	sarl $3, %eax
	movl %eax, cx_temp
	sarl $5, %eax
	andl $0xF, %eax
	movl %eax, px_cvg
7:	cmpl $0, om_acvgsel
	jne 9f
	cmpl $0, om_key_en
	jne 8f
	movl c_pixel+12, %eax
	addl %ebp, %eax			# + adith
	testl $0x100, %eax
	jz 10f
	movl $0xFF, %eax
10:	movl %eax, c_pixel+12
	jmp 12f
8:	movl keyalpha, %eax
	movl %eax, c_pixel+12
	jmp 12f
9:	cmpl $0, om_cvgxa
	je 11f
	movl cx_temp, %eax
	jmp 13f
11:	movl px_cvg, %eax
	shll $5, %eax
13:	cmpl $0xFF, %eax
	jle 14f
	movl $0xFF, %eax
14:	movl %eax, c_pixel+12
12:	movl c_shade+12, %eax		# blender shade alpha
	addl %ebp, %eax
	testl $0x100, %eax
	jz 15f
	movl $0xFF, %eax
15:	movl %eax, v_bshade
	popl %esi
	ret
	.bss
chroma_r:	.space 4
chroma_g:	.space 4
chroma_b:	.space 4
keyalpha:	.space 4
cx_temp:	.space 4
	.text

chroma_key_min:				# -> eax (angrylion chroma_key_min)
	pushl %ebx
	movl $0x7FFFFFFF, %ebx
	xorl %ecx, %ecx
1:	movl c_combined(,%ecx,4), %eax	# SIGN(col, 17)
	shll $15, %eax
	sarl $15, %eax
	testl %eax, %eax
	jle 2f
	movl %eax, %edx
	andl $0xF, %edx
	negl %eax
	cmpl $8, %edx
	jne 2f
	addl $0x10, %eax
2:	movl key_width(,%ecx,4), %edx
	shll $4, %edx
	addl %edx, %eax
	cmpl %ebx, %eax
	jge 3f
	movl %eax, %ebx
3:	incl %ecx
	cmpl $3, %ecx
	jb 1b
	movl %ebx, %eax
	testl %eax, %eax
	jns 4f
	xorl %eax, %eax
4:	cmpl $0xFF, %eax
	jle 5f
	movl $0xFF, %eax
5:	popl %ebx
	ret

# get_dither_noise(x = px_x, y = px_y) -> cdith (px_cdith), adith (ebp)
	.section .rodata
bayer:	.byte 0,4,1,5, 4,0,5,1, 3,7,2,6, 7,3,6,2
magic:	.byte 0,6,1,7, 4,2,5,3, 3,5,2,4, 7,1,6,0
	.balign 4
dith_tab: .long dn0, dn1, dn2, dn3, dn4, dn5, dn6, dn7
	.long dn8, dn9, dn10, dn11, dn12, dn13, dn14, dn15
	.text
get_dither_noise:
	cmpl $0, f_ditherlvl
	jne 1f
	call irand
	andl $7, %eax
	shll $6, %eax
	orl $0x20, %eax
	movl %eax, v_noise
1:	movl px_y, %ecx
	pushl %ecx
	movl sc_field, %ecx
	sarl %cl, (%esp)
	popl %eax
	andl $3, %eax
	shll $2, %eax
	movl px_x, %edx
	andl $3, %edx
	orl %eax, %edx			# edx = dither index
	movl f_rgbadith, %eax
	jmp *dith_tab(,%eax,4)
dn0:	movzbl magic(%edx), %eax
	movl %eax, px_cdith
	movl %eax, %ebp
	ret
dn1:	movzbl magic(%edx), %eax
	movl %eax, px_cdith
	notl %eax
	andl $7, %eax
	movl %eax, %ebp
	ret
dn2:	movzbl magic(%edx), %eax
	movl %eax, px_cdith
	jmp dn_noise
dn3:	movzbl magic(%edx), %eax
	movl %eax, px_cdith
	xorl %ebp, %ebp
	ret
dn4:	movzbl bayer(%edx), %eax
	movl %eax, px_cdith
	movl %eax, %ebp
	ret
dn5:	movzbl bayer(%edx), %eax
	movl %eax, px_cdith
	notl %eax
	andl $7, %eax
	movl %eax, %ebp
	ret
dn6:	movzbl bayer(%edx), %eax
	movl %eax, px_cdith
	jmp dn_noise
dn7:	movzbl bayer(%edx), %eax
	movl %eax, px_cdith
	xorl %ebp, %ebp
	ret
dn8:	pushl %edx
	call irand
	popl %edx
	movl %eax, px_cdith
	movzbl magic(%edx), %ebp
	ret
dn9:	pushl %edx
	call irand
	popl %edx
	movl %eax, px_cdith
	movzbl magic(%edx), %ebp
	notl %ebp
	andl $7, %ebp
	ret
dn10:	call irand
	movl %eax, px_cdith
	jmp dn_noise
dn11:	call irand
	movl %eax, px_cdith
	xorl %ebp, %ebp
	ret
dn12:	movl $7, px_cdith
	movzbl bayer(%edx), %ebp
	ret
dn13:	movl $7, px_cdith
	movzbl bayer(%edx), %ebp
	notl %ebp
	andl $7, %ebp
	ret
dn14:	movl $7, px_cdith
dn_noise:
	movl v_noise, %ebp
	shrl $6, %ebp
	andl $7, %ebp
	ret
dn15:	movl $7, px_cdith
	xorl %ebp, %ebp
	ret

# rgb_dither(eax = value) -> eax, for one channel; ecx = comparison value
rgb_dither1:
	movl %eax, %edx			# new = value > 247 ? 255 : (v & 0xF8) + 8
	cmpl $247, %eax
	jle 1f
	movl $255, %edx
	jmp 2f
1:	andl $0xF8, %edx
	addl $8, %edx
2:	pushl %edx
	movl %eax, %edx
	andl $7, %edx
	subl %edx, %ecx			# replacesign = (comp - (v & 7)) >> 31
	sarl $31, %ecx
	popl %edx
	subl %eax, %edx			# diff = new - v
	andl %ecx, %edx
	addl %edx, %eax
	ret
rgb_dither:				# px_fr/g/b, dith in px_cdith
	movl px_cdith, %eax
	movl %eax, d_r
	movl %eax, d_g
	movl %eax, d_b
	cmpl $2, om_rgbdsel
	jne 1f
	movl %eax, %edx
	andl $7, %edx
	movl %edx, d_r
	movl %eax, %edx
	shrl $3, %edx
	andl $7, %edx
	movl %edx, d_g
	shrl $6, %eax
	andl $7, %eax
	movl %eax, d_b
1:	movl px_fr, %eax
	movl d_r, %ecx
	call rgb_dither1
	movl %eax, px_fr
	movl px_fg, %eax
	movl d_g, %ecx
	call rgb_dither1
	movl %eax, px_fg
	movl px_fb, %eax
	movl d_b, %ecx
	call rgb_dither1
	movl %eax, px_fb
	ret
	.bss
d_r:	.space 4
d_g:	.space 4
d_b:	.space 4
	.text

# ------------------------------------------------------------------ memory

# pair16 read(eax = halfword index) -> eax = value, edx = hidden (2 bits)
rd_pair16:
	andl $0x7FFFFF, %eax
	cmpl $RDRAM_SIZE/2, %eax
	jae 1f
	movzbl rdram_hidden(%eax), %edx
	shll $1, %eax
	xorl $2, %eax
	movzwl rdram(%eax), %eax
	ret
1:	xorl %eax, %eax
	xorl %edx, %edx
	ret
# pair16 write(eax = halfword index, edx = value, ecx = hidden)
wr_pair16:
	andl $0x7FFFFF, %eax
	cmpl $RDRAM_SIZE/2, %eax
	jae 1f
	movb %cl, rdram_hidden(%eax)
	shll $1, %eax
	xorl $2, %eax
	movw %dx, rdram(%eax)
1:	ret

# fbread(px_cur) -> memory color, px_memcvg
fbread:
	cmpl $0, om_imgread
	je 3f
	cmpl $3, fb_size
	je 2f
	cmpl $2, fb_size
	jne 3f				# (4/8-bit: later)
	movl fb_addr, %eax		# 16-bit
	shrl $1, %eax
	addl px_cur, %eax
	call rd_pair16
	cmpl $0, fb_fmt
	jne 1f
	movl %eax, %ecx			# RGBA: r, g, b; cvg = bit0 << 2 | hidden
	shrl $8, %ecx
	andl $0xF8, %ecx
	movl %ecx, c_memory
	movl %eax, %ecx
	andl $0x7C0, %ecx
	shrl $3, %ecx
	movl %ecx, c_memory+4
	movl %eax, %ecx
	andl $0x3E, %ecx
	shll $2, %ecx
	movl %ecx, c_memory+8
	andl $1, %eax
	shll $2, %eax
	orl %edx, %eax
	jmp 4f
1:	movl %eax, %ecx			# intensity
	shrl $8, %ecx
	movl %ecx, c_memory
	movl %ecx, c_memory+4
	movl %ecx, c_memory+8
	shrl $5, %eax
	andl $7, %eax
4:	movl %eax, px_memcvg
	shll $5, %eax
	movl %eax, c_memory+12
	ret
2:	movl fb_addr, %eax		# 32-bit
	shrl $2, %eax
	addl px_cur, %eax
	shll $2, %eax
	andl $0xFFFFFF, %eax
	xorl %edx, %edx
	cmpl $RDRAM_SIZE, %eax
	jae 5f
	movl rdram(%eax), %edx
5:	movl %edx, %eax
	shrl $24, %eax
	movl %eax, c_memory
	movl %edx, %eax
	shrl $16, %eax
	andl $0xFF, %eax
	movl %eax, c_memory+4
	movl %edx, %eax
	shrl $8, %eax
	andl $0xFF, %eax
	movl %eax, c_memory+8
	movl %edx, %eax
	shrl $5, %eax
	andl $7, %eax
	movl %eax, px_memcvg
	andl $0xE0, %edx
	movl %edx, c_memory+12
	ret
3:	movl $7, px_memcvg
	movl $0xE0, c_memory+12
	ret

# finalize_spanalpha -> eax
finalize_spanalpha:
	movl om_cvgdest, %eax
	cmpl $1, %eax
	je 2f
	cmpl $2, %eax
	je 3f
	cmpl $3, %eax
	je 4f
	movl px_cvg, %eax		# clamp
	cmpl $0, px_blend_en
	jne 1f
	decl %eax
	jmp 5f
1:	addl px_memcvg, %eax
5:	testl $8, %eax
	jnz 6f
	andl $7, %eax
	ret
6:	movl $7, %eax
	ret
2:	movl px_cvg, %eax		# wrap
	addl px_memcvg, %eax
	andl $7, %eax
	ret
3:	movl $7, %eax			# zap
	ret
4:	movl px_memcvg, %eax		# save
	ret

# fbwrite(px_cur, px_fr/fg/fb)
fbwrite:
	cmpl $3, fb_size
	je 2f
	cmpl $2, fb_size
	jne 9f
	call finalize_spanalpha		# 16-bit
	movl %eax, %ecx			# finalcvg
	cmpl $0, fb_fmt
	jne 1f
	movl px_fr, %edx		# RGBA 5551
	andl $~7, %edx
	shll $8, %edx
	movl px_fg, %eax
	andl $~7, %eax
	shll $3, %eax
	orl %eax, %edx
	movl px_fb, %eax
	andl $~7, %eax
	shrl $2, %eax
	orl %eax, %edx
	jmp 3f
1:	movl px_fr, %edx		# intensity: r << 8 | cvg << 5
	shll $8, %edx
	movl %ecx, %eax
	shll $5, %eax
	orl %eax, %edx
	xorl %ecx, %ecx
3:	movl %ecx, %eax
	shrl $2, %eax
	orl %eax, %edx
	andl $0xFFFF, %edx
	andl $3, %ecx
	movl fb_addr, %eax
	shrl $1, %eax
	addl px_cur, %eax
	jmp wr_pair16
2:	call finalize_spanalpha		# 32-bit
	shll $5, %eax
	movl px_fr, %edx
	shll $24, %edx
	orl %eax, %edx
	movl px_fg, %eax
	shll $16, %eax
	orl %eax, %edx
	movl px_fb, %eax
	shll $8, %eax
	orl %eax, %edx
	movl fb_addr, %eax
	shrl $2, %eax
	addl px_cur, %eax
	andl $0x3FFFFF, %eax
	cmpl $RDRAM_SIZE/4, %eax
	jae 9f
	movl %edx, rdram(,%eax,4)
	shll $1, %eax
	xorl %ecx, %ecx			# hidden: (g & 1) ? 3 : 0, then 0
	testl $1, px_fg
	jz 4f
	movl $3, %ecx
4:	movb %cl, rdram_hidden(%eax)
	movb $0, rdram_hidden+1(%eax)
9:	ret

# ------------------------------------------------------------------ z buffer

z_decompress:				# eax = stored z -> eax (18 bits)
	shrl $2, %eax
	andl $0x3FFF, %eax
	movl %eax, %ecx
	shrl $11, %ecx			# exponent
	andl $0x7FF, %eax		# mantissa
	pushl %ecx
	movzbl zdec_shift(%ecx), %ecx
	shll %cl, %eax
	popl %ecx
	addl zdec_add(,%ecx,4), %eax
	andl $0x3FFFF, %eax
	ret
	.section .rodata
zdec_shift:	.byte 6, 5, 4, 3, 2, 1, 0, 0
	.balign 4
zdec_add:	.long 0, 0x20000, 0x30000, 0x38000, 0x3C000, 0x3E000, 0x3F000, 0x3F800
	.text
z_compress:				# eax = z (18 bits) -> eax (z_com_table)
	andl $0x3FFFF, %eax
	movl %eax, %ecx
	shrl $11, %ecx
	andl $0x7F, %ecx
	cmpl $0x40, %ecx
	jae 1f
	shrl $4, %eax
	andl $0x1FFC, %eax
	ret
1:	cmpl $0x60, %ecx
	jae 2f
	shrl $3, %eax
	andl $0x1FFC, %eax
	orl $0x2000, %eax
	ret
2:	cmpl $0x70, %ecx
	jae 3f
	shrl $2, %eax
	andl $0x1FFC, %eax
	orl $0x4000, %eax
	ret
3:	cmpl $0x78, %ecx
	jae 4f
	shrl $1, %eax
	andl $0x1FFC, %eax
	orl $0x6000, %eax
	ret
4:	cmpl $0x7C, %ecx
	jae 5f
	andl $0x1FFC, %eax
	orl $0x8000, %eax
	ret
5:	cmpl $0x7E, %ecx
	jae 6f
	shll $1, %eax
	andl $0x1FFC, %eax
	orl $0xA000, %eax
	ret
6:	shll $2, %eax
	andl $0x1FFC, %eax
	cmpl $0x7E, %ecx
	jne 7f
	orl $0xC000, %eax
	ret
7:	orl $0xE000, %eax
	ret
dz_compress:				# eax -> eax
	xorl %edx, %edx
	testl $0xFF00, %eax
	jz 1f
	orl $8, %edx
1:	testl $0xF0F0, %eax
	jz 2f
	orl $4, %edx
2:	testl $0xCCCC, %eax
	jz 3f
	orl $2, %edx
3:	testl $0xAAAA, %eax
	jz 4f
	orl $1, %edx
4:	movl %edx, %eax
	ret
hibit:					# eax (16 bits) -> highest set bit as a value
	testl %eax, %eax
	jz 1f
	bsrl %eax, %ecx
	movl $1, %eax
	shll %cl, %eax
1:	ret

# z_compare -> eax = write enable; sets px_blend_en, px_prewrap, px_cvg
z_compare:
	pushl %ebx
	pushl %esi
	pushl %edi
	cmpl $0, om_zcmp
	je .Lzc_off
	movl px_zb, %eax
	call rd_pair16
	movl %eax, %ebx			# zval
	movl %edx, %esi			# hval
	call z_decompress
	movl %eax, zc_oz
	movl %ebx, %eax			# rawdzmem
	andl $3, %eax
	shll $2, %eax
	orl %esi, %eax
	movl %eax, %edi
	cmpl $0, f_realbl
	je 1f
	movl px_dzenc, %eax		# blender shifters
	subl %edi, %eax
	call clamp04
	movl %eax, blshifta
	movl %edi, %eax
	subl px_dzenc, %eax
	call clamp04
	movl %eax, blshiftb
1:	movl %edi, %ecx			# dzmem = 1 << rawdzmem
	movl $1, %eax
	shll %cl, %eax
	movl %eax, %esi
	movl $0, zc_coplanar
	movl %ebx, %eax			# precision factor
	shrl $13, %eax
	andl $0xF, %eax
	cmpl $3, %eax
	jae 3f
	cmpl $0x8000, %esi
	je 2f
	movl %eax, %ecx
	movl $16, %eax
	shrl %cl, %eax			# modifier
	shll $1, %esi
	cmpl %eax, %esi
	jae 3f
	movl %eax, %esi
	jmp 3f
2:	movl $1, zc_coplanar
	movl $0xFFFF, %esi
3:	movl px_dzpix, %eax		# dznew = lut[dzpix | dzmem]
	orl %esi, %eax
	andl $0xFFFF, %eax
	call hibit
	movl %eax, zc_dznot
	shll $3, %eax
	movl %eax, zc_dznew
	movl px_sz, %ebx
	andl $0x3FFFF, %ebx		# sz
	movl $1, zc_farther
	cmpl $0, zc_coplanar
	jne 4f
	leal (%ebx,%eax), %ecx
	cmpl zc_oz, %ecx
	jae 4f
	movl $0, zc_farther
4:	movl px_memcvg, %eax		# overflow
	addl px_cvg, %eax
	andl $8, %eax
	movl %eax, px_prewrap
	movl $1, px_blend_en
	cmpl $0, om_force_blend
	jne 5f
	movl $0, px_blend_en
	testl %eax, %eax
	jnz 5f
	cmpl $0, om_aa
	je 5f
	movl zc_farther, %eax
	movl %eax, px_blend_en
5:	xorl %eax, %eax			# infront, nearer, max
	cmpl zc_oz, %ebx
	setb %al
	movl %eax, zc_infront
	movl $1, zc_nearer
	cmpl $0, zc_coplanar
	jne 6f
	movl %ebx, %eax
	subl zc_dznew, %eax
	cmpl zc_oz, %eax
	jle 6f
	movl $0, zc_nearer
6:	xorl %eax, %eax
	cmpl $0x3FFFF, zc_oz
	sete %al
	movl %eax, zc_max
	movl om_zmode, %eax
	cmpl $1, %eax
	je .Lzc_inter
	cmpl $2, %eax
	je .Lzc_trans
	cmpl $3, %eax
	je .Lzc_decal
.Lzc_opaque:
	movl $1, %eax
	cmpl $0, zc_max
	jne 9f
	movl zc_nearer, %eax
	cmpl $0, px_prewrap
	je 9f
	movl zc_infront, %eax
	jmp 9f
.Lzc_inter:
	cmpl $0, zc_infront
	je .Lzc_opaque
	cmpl $0, zc_farther
	je .Lzc_opaque
	cmpl $0, px_prewrap
	je .Lzc_opaque
	movl zc_dznot, %eax		# cvg scaled by the depth difference
	andl $0xFFFF, %eax
	call dz_compress
	movl %eax, %ecx
	movl zc_oz, %eax
	shrl %cl, %eax
	movl %ebx, %edx
	shrl %cl, %edx
	subl %edx, %eax
	andl $0xF, %eax
	imull px_cvg, %eax
	shrl $3, %eax
	andl $0xF, %eax
	movl %eax, px_cvg
	movl $1, %eax
	jmp 9f
.Lzc_trans:
	movl zc_infront, %eax
	orl zc_max, %eax
	jmp 9f
.Lzc_decal:
	xorl %eax, %eax
	cmpl $0, zc_farther
	je 9f
	cmpl $0, zc_nearer
	je 9f
	cmpl $0, zc_max
	jne 9f
	movl $1, %eax
	jmp 9f
.Lzc_off:
	cmpl $0, f_realbl
	je 7f
	movl $0, blshifta
	movl px_dzenc, %eax
	movl $4, %edx
	cmpl $0xB, %eax
	jl 8f
	movl $0xF, %edx
	subl %eax, %edx
8:	movl %edx, blshiftb
7:	movl px_memcvg, %eax
	addl px_cvg, %eax
	andl $8, %eax
	movl %eax, px_prewrap
	movl $1, px_blend_en
	cmpl $0, om_force_blend
	jne 10f
	xorl %edx, %edx
	testl %eax, %eax
	jnz 11f
	movl om_aa, %edx
11:	movl %edx, px_blend_en
10:	movl $1, %eax
9:	popl %edi
	popl %esi
	popl %ebx
	ret
clamp04:
	testl %eax, %eax
	jns 1f
	xorl %eax, %eax
1:	cmpl $4, %eax
	jle 2f
	movl $4, %eax
2:	ret
	.bss
zc_oz:		.space 4
zc_coplanar:	.space 4
zc_dznot:	.space 4
zc_dznew:	.space 4
zc_farther:	.space 4
zc_infront:	.space 4
zc_nearer:	.space 4
zc_max:		.space 4
	.text

z_store:				# px_zb, px_sz, px_dzenc
	movl px_sz, %eax
	call z_compress
	movl px_dzenc, %edx
	shrl $2, %edx
	orl %eax, %edx
	movl px_dzenc, %ecx
	andl $3, %ecx
	movl px_zb, %eax
	jmp wr_pair16

# ------------------------------------------------------------------ blender

# blender_equation_cycle0 -> px_fr, px_fg, px_fb
blender_eq0:
	pushl %ebx
	movl bl_1b_a, %eax
	movl (%eax), %ebx
	sarl $3, %ebx			# blend1a
	movl bl_2b_a, %eax
	movl (%eax), %ecx
	sarl $3, %ecx			# blend2a
	cmpl $c_memory+12, bl_2b_a
	jne 1f
	pushl %ecx
	movl blshifta, %ecx
	sarl %cl, %ebx
	andl $0x3C, %ebx
	movl blshiftb, %ecx
	sarl %cl, (%esp)
	popl %ecx
	orl $3, %ecx
1:	movl %ebx, be_1a
	movl %ecx, be_2a
	movl bl_1a_r, %esi
	movl bl_2a_r, %edi
	call be_chan
	movl %eax, px_fr
	movl bl_1a_g, %esi
	movl bl_2a_g, %edi
	call be_chan
	movl %eax, px_fg
	movl bl_1a_b, %esi
	movl bl_2a_b, %edi
	call be_chan
	movl %eax, px_fb
	popl %ebx
	ret
be_chan:				# esi/edi = input pointers -> eax
	movl (%esi), %eax
	imull be_1a, %eax
	movl be_2a, %edx
	incl %edx
	imull (%edi), %edx
	addl %edx, %eax			# bl
	cmpl $0, om_force_blend
	jne 1f
	movl be_1a, %edx		# sum = ((1a & ~3) + (2a & ~3) + 4) << 9
	andl $~3, %edx
	movl be_2a, %ecx
	andl $~3, %ecx
	addl %ecx, %edx
	addl $4, %edx
	shll $9, %edx
	sarl $2, %eax
	andl $0x7FF, %eax
	orl %edx, %eax
	andl $0x7FFF, %eax
	movzbl bldiv_tab(%eax), %eax
	ret
1:	sarl $5, %eax
	andl $0xFF, %eax
	ret
	.bss
be_1a:	.space 4
be_2a:	.space 4
	.text

# blender_1cycle -> eax = write enable (px_fr/fg/fb)
blender_1cycle:
	pushl %esi
	pushl %edi
	cmpl $0, om_acmp		# alpha compare
	je 2f
	movl c_blend+12, %eax
	cmpl $0, om_dithalpha
	je 1f
	call irand
	andl $0xFF, %eax
1:	cmpl %eax, c_pixel+12
	jl .Lb_no
2:	movl px_cvg, %eax		# coverage (or the cvbit)
	cmpl $0, om_aa
	jne 3f
	movl px_cvbit, %eax
3:	testl %eax, %eax
	jz .Lb_no
	cmpl $0, om_coloroncvg
	je 4f
	cmpl $0, px_prewrap
	je 7f
4:	cmpl $0, px_blend_en
	je 5f
	cmpl $0, f_preject1
	je 6f
	cmpl $0xFF, c_pixel+12
	jl 6f
5:	movl bl_1a_r, %eax		# no blend: the first input
	movl (%eax), %eax
	movl %eax, px_fr
	movl bl_1a_g, %eax
	movl (%eax), %eax
	movl %eax, px_fg
	movl bl_1a_b, %eax
	movl (%eax), %eax
	movl %eax, px_fb
	jmp 8f
6:	movl bl_1b_a, %eax
	movl (%eax), %eax
	notl %eax
	andl $0xFF, %eax
	movl %eax, c_invpix+12
	call blender_eq0
	jmp 8f
7:	movl bl_2a_r, %eax		# color on cvg without wrap: memory side
	movl (%eax), %eax
	movl %eax, px_fr
	movl bl_2a_g, %eax
	movl (%eax), %eax
	movl %eax, px_fg
	movl bl_2a_b, %eax
	movl (%eax), %eax
	movl %eax, px_fb
8:	cmpl $3, om_rgbdsel
	je 9f
	call rgb_dither
9:	movl $1, %eax
	popl %edi
	popl %esi
	ret
.Lb_no:	xorl %eax, %eax
	popl %edi
	popl %esi
	ret

# ------------------------------------------------------------------ spans

	.bss
	.globl px_cvg
px_x:		.space 4
px_y:		.space 4
px_cur:		.space 4
px_zb:		.space 4
px_cvg:		.space 4
px_cvbit:	.space 4
px_offx:	.space 4
px_offy:	.space 4
px_memcvg:	.space 4
px_blend_en:	.space 4
px_prewrap:	.space 4
px_cdith:	.space 4
px_adith:	.space 4
px_fr:		.space 4
px_fg:		.space 4
px_fb:		.space 4
px_sz:		.space 4
px_dzpix:	.space 4
px_dzenc:	.space 4
s_r:		.space 4		# running attributes
s_g:		.space 4
s_b:		.space 4
s_a:		.space 4
s_z:		.space 4
i_r:		.space 4		# per-pixel increments
i_g:		.space 4
i_b:		.space 4
i_a:		.space 4
i_z:		.space 4
px_xinc:	.space 4
px_len:		.space 4
	.globl cvgbuf
cvgbuf:		.space 1040
	.text

# compute_cvg(line in edi): coverage masks into cvgbuf
	.macro CVG_EDGE side, val	# -> eax = leftcvghex/rightcvghex(val, fmask)
	movl \val, %eax
	andl $7, %eax
	incl %eax
	shrl $1, %eax
	movl %eax, %ecx
	.ifc \side,right
	movl $0xF0, %eax
	.else
	movl $0x0F, %eax
	.endif
	shrl %cl, %eax
	andl cv_fmask, %eax
	.endm
compute_cvg:
	pushl %ebx
	pushl %esi
	movl span_lx(,%edi,4), %esi	# purge range (start, end)
	movl span_rx(,%edi,4), %ebx
	cmpl $0, e_flip
	je 1f
	xchgl %esi, %ebx
1:	movl %esi, cv_ps
	movl %ebx, cv_pe
	cmpl %esi, %ebx
	jl .Lcv_done
	movl %esi, %ecx			# memset 0xFF
2:	movb $0xFF, cvgbuf(%ecx)
	incl %ecx
	cmpl %ebx, %ecx
	jle 2b
	xorl %ecx, %ecx			# sub-scanlines
.Lcv_sub:
	movl %ecx, cv_i
	movl $0xA, %eax			# fmask = 0xA >> (i & 1)
	andl $1, %ecx
	shrl %cl, %eax
	movl %eax, cv_fmask
	movl cv_i, %ecx			# maskshift = (i - 2) & 4
	subl $2, %ecx
	andl $4, %ecx
	movl %ecx, cv_shift
	shll %cl, %eax
	notl %eax
	movl %eax, cv_clear		# ~fmaskshifted
	movl cv_i, %ecx
	leal (%ecx,%edi,4), %eax
	cmpb $0, span_inval(%eax)
	jne .Lcv_inval
	movzwl span_minx(,%eax,2), %edx
	movl %edx, cv_minor
	movzwl span_majx(,%eax,2), %edx
	movl %edx, cv_major
	movl cv_minor, %esi
	sarl $3, %esi			# minorint
	movl cv_major, %ebx
	sarl $3, %ebx			# majorint
	cmpl $0, e_flip
	je .Lcv_noflip
	# flip: clear ps..majorint, minorint..pe
	movl cv_ps, %ecx
3:	cmpl %ebx, %ecx
	jg 4f
	movl cv_clear, %eax
	andb %al, cvgbuf(%ecx)
	incl %ecx
	jmp 3b
4:	movl %esi, %ecx
5:	cmpl cv_pe, %ecx
	jg 6f
	movl cv_clear, %eax
	andb %al, cvgbuf(%ecx)
	incl %ecx
	jmp 5b
6:	cmpl %ebx, %esi
	jl .Lcv_next
	jg 7f
	CVG_EDGE right, cv_minor	# same pixel: right(minor) & left(major)
	pushl %eax
	CVG_EDGE left, cv_major
	andl (%esp), %eax
	addl $4, %esp
	movl cv_shift, %ecx
	shll %cl, %eax
	orb %al, cvgbuf(%ebx)
	jmp .Lcv_next
7:	CVG_EDGE right, cv_minor
	movl cv_shift, %ecx
	shll %cl, %eax
	orb %al, cvgbuf(%esi)
	CVG_EDGE left, cv_major
	movl cv_shift, %ecx
	shll %cl, %eax
	orb %al, cvgbuf(%ebx)
	jmp .Lcv_next
.Lcv_noflip:				# clear ps..minorint, majorint..pe
	movl cv_ps, %ecx
3:	cmpl %esi, %ecx
	jg 4f
	movl cv_clear, %eax
	andb %al, cvgbuf(%ecx)
	incl %ecx
	jmp 3b
4:	movl %ebx, %ecx
5:	cmpl cv_pe, %ecx
	jg 6f
	movl cv_clear, %eax
	andb %al, cvgbuf(%ecx)
	incl %ecx
	jmp 5b
6:	cmpl %esi, %ebx
	jl .Lcv_next
	jg 7f
	CVG_EDGE left, cv_minor		# same: left(minor) & right(major)
	pushl %eax
	CVG_EDGE right, cv_major
	andl (%esp), %eax
	addl $4, %esp
	movl cv_shift, %ecx
	shll %cl, %eax
	orb %al, cvgbuf(%ebx)
	jmp .Lcv_next
7:	CVG_EDGE left, cv_minor
	movl cv_shift, %ecx
	shll %cl, %eax
	orb %al, cvgbuf(%esi)
	CVG_EDGE right, cv_major
	movl cv_shift, %ecx
	shll %cl, %eax
	orb %al, cvgbuf(%ebx)
	jmp .Lcv_next
.Lcv_inval:
	movl cv_ps, %ecx
8:	cmpl cv_pe, %ecx
	jg .Lcv_next
	movl cv_clear, %eax
	andb %al, cvgbuf(%ecx)
	incl %ecx
	jmp 8b
.Lcv_next:
	movl cv_i, %ecx
	incl %ecx
	cmpl $4, %ecx
	jb .Lcv_sub
.Lcv_done:
	popl %esi
	popl %ebx
	ret
	.bss
cv_ps:		.space 4
cv_pe:		.space 4
cv_i:		.space 4
cv_fmask:	.space 4
cv_shift:	.space 4
cv_clear:	.space 4
cv_minor:	.space 4
cv_major:	.space 4
	.text

# rgba_correct / z_correct for the current pixel (px_offx/offy, px_cvg)
rgba_correct:
	pushl %ebx
	xorl %ebx, %ebx
1:	movl s_r(,%ebx,4), %eax		# sX = X >> 14
	sarl $14, %eax
	cmpl $8, px_cvg
	jne 2f
	sarl $2, %eax
	jmp 3f
2:	shll $2, %eax
	movl px_offx, %ecx
	imull spans_cdr(,%ebx,4), %ecx
	addl %ecx, %eax
	movl px_offy, %ecx
	imull spans_drdy(,%ebx,4), %ecx
	addl %ecx, %eax
	sarl $4, %eax
3:	CLAMP9 %eax
	movl %eax, c_shade(,%ebx,4)
	incl %ebx
	cmpl $4, %ebx
	jb 1b
	popl %ebx
	ret
z_correct:				# px_sz
	movl px_sz, %eax
	cmpl $8, px_cvg
	jne 1f
	sarl $3, %eax
	jmp 2f
1:	shll $2, %eax
	movl px_offx, %ecx
	imull spans_cdz, %ecx
	addl %ecx, %eax
	movl px_offy, %ecx
	imull spans_dzdy, %ecx
	addl %ecx, %eax
	sarl $5, %eax
2:	movl %eax, %ecx
	andl $0x60000, %ecx
	cmpl $0x40000, %ecx
	je 3f
	cmpl $0x60000, %ecx
	je 4f
	andl $0x3FFFF, %eax
	jmp 5f
3:	movl $0x3FFFF, %eax
	jmp 5f
4:	xorl %eax, %eax
5:	movl %eax, px_sz
	ret

# render_1cycle -- angrylion render_spans_1cycle_notex
	.globl render_1cycle
render_1cycle:
	pushl %ebx
	pushl %esi
	pushl %edi
	pushl %ebp
	movl $1, px_xinc		# increments by direction
	xorl %ebx, %ebx
1:	movl spans_dr(,%ebx,4), %eax
	cmpl $0, e_flip
	jne 2f
	negl %eax
2:	movl %eax, i_r(,%ebx,4)
	incl %ebx
	cmpl $5, %ebx			# r g b a z (spans_dz follows spans_da)
	jb 1b
	cmpl $0, e_flip
	jne 3f
	movl $-1, px_xinc
3:	movl spans_dzpix, %eax		# z source
	cmpl $0, om_zsrc
	je 4f
	movl prim_dz, %eax
	movl $0, i_z
	movl $0, spans_cdz
	movl $0, spans_dzdy
4:	movl %eax, px_dzpix
	andl $0xFFFF, %eax
	call dz_compress
	movl %eax, px_dzenc
	movl $7, px_cdith
	xorl %ebp, %ebp			# adith
	movl e_yhlimit, %edi
	sarl $2, %edi
.Lr_line:
	movl e_yllimit, %eax
	sarl $2, %eax
	cmpl %eax, %edi
	jg .Lr_done
	cmpl $0, %edi
	jl .Lr_nextline
	cmpl $1024, %edi
	jge .Lr_nextline
	cmpb $0, span_valid(%edi)
	je .Lr_nextline
	movl %edi, px_y
	movl span_r(,%edi,4), %eax
	movl %eax, s_r
	movl span_g(,%edi,4), %eax
	movl %eax, s_g
	movl span_b(,%edi,4), %eax
	movl %eax, s_b
	movl span_a(,%edi,4), %eax
	movl %eax, s_a
	movl span_z(,%edi,4), %eax
	cmpl $0, om_zsrc
	je 5f
	movl prim_z, %eax
5:	movl %eax, s_z
	movl span_rx(,%edi,4), %eax	# x = xendsc
	movl %eax, px_x
	movl fb_width, %edx
	imull %edi, %edx
	addl %eax, %edx
	movl %edx, px_cur
	movl zb_addr, %eax
	shrl $1, %eax
	addl %edx, %eax
	movl %eax, px_zb
	movl span_lx(,%edi,4), %eax	# length, scdiff
	movl span_rx(,%edi,4), %edx
	movl span_unscrx(,%edi,4), %ecx
	cmpl $0, e_flip
	jne 6f
	subl %eax, %edx			# !flip: rx - lx, xend - rx
	movl %edx, px_len
	subl span_rx(,%edi,4), %ecx
	jmp 7f
6:	subl %edx, %eax			# flip: lx - rx, rx - xend
	movl %eax, px_len
	movl span_rx(,%edi,4), %eax
	subl %ecx, %eax
	movl %eax, %ecx
7:	pushl %ecx
	call compute_cvg
	popl %ecx
	testl %ecx, %ecx
	jz 8f
	andl $0xFFF, %ecx
	xorl %ebx, %ebx
9:	movl i_r(,%ebx,4), %eax
	imull %ecx, %eax
	addl %eax, s_r(,%ebx,4)
	incl %ebx
	cmpl $5, %ebx
	jb 9b
8:	cmpl $0, px_len
	jl .Lr_nextline
.Lr_pixel:
	movl s_z, %eax
	sarl $10, %eax
	andl $0x3FFFFF, %eax
	movl %eax, px_sz
	movl px_x, %eax
	andl $1023, %eax
	movzbl cvgbuf(%eax), %eax
	movzbl cv_tab(,%eax,4), %ecx
	movl %ecx, px_cvg
	movzbl cv_tab+1(,%eax,4), %ecx
	movl %ecx, px_cvbit
	movzbl cv_tab+2(,%eax,4), %ecx
	movl %ecx, px_offx
	movzbl cv_tab+3(,%eax,4), %ecx
	movl %ecx, px_offy
	call rgba_correct
	call z_correct
	cmpl $2, f_ditherlvl
	jae 10f
	call get_dither_noise
10:	call combiner_1cycle
	call fbread
	call z_compare
	testl %eax, %eax
	jz 11f
	call blender_1cycle
	testl %eax, %eax
	jz 11f
	call fbwrite
	cmpl $0, om_zupd
	je 11f
	call z_store
11:	xorl %ebx, %ebx			# step
12:	movl i_r(,%ebx,4), %eax
	addl %eax, s_r(,%ebx,4)
	incl %ebx
	cmpl $5, %ebx
	jb 12b
	movl px_xinc, %eax
	addl %eax, px_x
	addl %eax, px_cur
	addl %eax, px_zb
	decl px_len
	jns .Lr_pixel
.Lr_nextline:
	incl %edi
	jmp .Lr_line
.Lr_done:
	popl %ebp
	popl %edi
	popl %esi
	popl %ebx
	ret
