# core/dos/vd_kernel.s -- the 3dfx raster kernel: N64 primitives drawn by
# a Voodoo Graphics / Voodoo 2 (voodoo.s: the card, display, transfers).
#
# Entries (raster.s kernel interface): vd_tri, vd_texrect, vd_fillrect,
# vd_tload; vd_present is in voodoo.s.  Per primitive:
#
#  1. Target (vd_target).  The Voodoo draws only "screen" colour images:
#     16/32 bpp, 256..640 wide, as wide as the VI's WIDTH (when set), not
#     the depth image.  Anything else (render-to-texture, odd buffers) is
#     the CPU kernel's, in RDRAM, unchanged.  A new screen image after a
#     drawn, unshown one shows that one first (swap), then draws into the
#     back buffer.  Images 320 wide and less are drawn at 2x (640x480).
#  2. State (vd_prep), derived when the RDP state changed (pp_dirty, the
#     CPU kernel's pp_setup) and written to the chip only when different:
#     - combiner: searched, not pattern-matched (vd_ccfind): the N64
#       combiner (both cycles, the CPU kernel's own cc_eval) and the
#       Voodoo colour/alpha combine unit (86Box's equations) are evaluated
#       on fixed pseudo-random inputs (texel, shade, prim, env, ...) for
#       every Voodoo configuration (other = iterated/texture/color1, local
#       = iterated/color0, sub, factor, add, invert) and each placement of
#       PRIM / ENV / white in color0 / color1; the first that matches on
#       all inputs (within 3/255) is used.  Results are cached by the
#       combine words.  If none matches but the first cycle (or the one
#       cycle) does not depend on shade, that part is "baked": evaluated
#       by the CPU per texel into the texture, and the search is run on
#       what is left.  Else an approximation (texel * shade) is drawn and
#       counted (debug cores log the counts).
#     - texture (vd_texture): the tile's texels as the CPU kernel samples
#       them (texel(): wrap, mirror, clamp, TLUT) for one period / the
#       clamp range, enlarged to a power of two that the Voodoo can wrap
#       or clamp the same way, as AI88 (grey), ARGB1555 (1-bit alpha) or
#       ARGB4444; cached by a hash of the TMEM bytes and tile state, kept
#       in a ring in texture memory.
#     - blender: alpha blending for IN*a + MEM*(1-a) style modes, the
#       2-cycle fog blend through the fog unit (fog factor = shade alpha),
#       alpha compare, alpha-as-coverage (alpha test >= 8 + blend),
#       depth (<=, decal as a -0x200 depth bias, prim depth as a flat Z).
#  3. Geometry: plane equations (value at 0,0, d/dx, d/dy) for R G B Z A
#     S T W from the vertices (or the rectangle), clipped to a guard band,
#     written as the float registers (fvertex, fstart, fdX, fdY,
#     ftriangleCMD).
#
# Fallbacks to the CPU: off-screen targets; framebuffer reads: a TMEM
# load from the image the Voodoo is drawing or showing (vd_tload) first
# reads it back into RDRAM (downscaled); images drawn by the CPU are
# copied to the screen by vd_present.

	.include "defs.inc"
	.include "rdp.inc"
	.include "dos.inc"
	.include "voodoo.inc"

	.set RDRAM_MASK, 0x007FFFFF
	.set NCC, 64			# combiner cache entries
	.set NTEX, 1024			# texture cache entries
	.set TEX_LO, 0x30000		# texture ring (below: LOD offsets)
	.set TEX_HI, 0x200000		# 2 MiB per TMU
	.set GUARD_LO, -1000		# screen coordinates kept inside
	.set GUARD_HI, 1600

	.bss
	.balign 4
	.globl vd_texgen
vd_mode:	.space 4		# 1: the Voodoo draws the current image
vd_ccimg:	.space 4		# the image last classified
vd_ccw:		.space 4
vd_ccs:		.space 4
vd_sdirty:	.space 4		# derived state must be recomputed
vd_texgen:	.space 4		# bumped by every TMEM load
vd_rbgen:	.space 4		# back buffer drawn since the last read-back
vd_rbfront:	.space 4		# front buffer already read back
	.globl vd_dbg
vd_dbg:		.space 4		# debug: log this frame

	# chip state as last written (-1 / changed: write again)
vh_fbzcp:	.space 4
vh_fog:		.space 4
vh_alpha:	.space 4
vh_fbz:		.space 4
vh_clipx:	.space 4
vh_clipy:	.space 4
vh_c0:		.space 4
vh_c1:		.space 4
vh_fogc:	.space 4
vh_za:		.space 4
vh_tmode:	.space 4
vh_tlod:	.space 4
vh_tbase:	.space 4

	# derived state for the next primitives
vs_fbzcp:	.space 4		# colour path (with CP_TEXTURE)
vs_asg:		.space 4		# color0 / color1 assignment
vs_bake:	.space 4		# 0 none, 1 cycle 1 baked, 2 all baked
vs_tex:		.space 4		# texture used
vs_alpha:	.space 4
vs_fog:		.space 4
vs_fbz:		.space 4
vs_za:		.space 4
vs_copy:	.space 4		# copy-mode rectangle
	# texture coordinate transform: s' = (s * k - off) * mul (+ half)
vs_k:		.space 4		# floats
vs_offs:	.space 4
vs_offt:	.space 4
vs_ks:		.space 4
vs_kt:		.space 4
vs_mul:		.space 4
vs_half:	.space 4
vs_tmode:	.space 4		# texture registers of the current texture
vs_tlod:	.space 4
vs_tbase:	.space 4
vt_lastgen:	.space 4		# texture fast path: unchanged since
vt_lasttile:	.space 4
vt_lastpx:	.space 4
vt_lastws:	.space 4

	# combiner search
cs_key0:	.space 4
cs_key1:	.space 4
cs_exp:		.space 4*4		# expected RGBA per vector
cs_c0:		.space 4*4		# color0 / color1 per vector
cs_c1:		.space 4*4
cs_sh:		.space 4*4		# the iterated colour per vector
cs_zero:	.space 4		# second pass: unmappable constants 0
cs_imod:	.space 4		# iterated = shade x: 0 1, 1/2 prim/env rgb, 3/4 rgba
vs_imod:	.space 4
cs_word:	.space 4
cs_aok:		.space 6*4		# alpha configuration per (a_sel, alocal), or -1
cs_pxsave:	.space S_COUNT*4
cs_mode:	.space 4		# 0 full pipeline, 1 cycle 2 on T, 2 identity
cs_cache:	.space NCC*16		# w0, w1|two<<31, word, asg|bake<<8|ok<<16

	# planes, in register order R G B Z A S T W
pl_b:		.space 8*4		# value at (0, 0)
pl_x:		.space 8*4		# d/dx
pl_y:		.space 8*4		# d/dy
	# vertices: x y, then R G B Z A S T W (raw: S = s*q, T = t*q, W = q)
vv:		.space 3*10*4
	# polygon for clipping: x y pairs
poly:		.space 16*8
poly2:		.space 16*8
poly_n:		.space 4
vt_f:		.space 4		# scratch
vt_cw:		.space 4
vt_i:		.space 4

	# texture cache: hash, check, base, tmode, tlod, epoch, (pad 2)
tc_ent:		.space NTEX*32
tc_epoch:	.space 4
tc_next:	.space 4		# ring allocation
tx_w:		.space 4		# texture being made: size, lod
tx_h:		.space 4
tx_lod:		.space 4
tx_fmt:		.space 4
tx_clamp:	.space 4		# TM_CLAMPS / TM_CLAMPT bits
tx_hash:	.space 4
tx_chk:		.space 4
tx_gray:	.space 4
tx_a1:		.space 4		# alpha only 0 / 255
	.balign 32
tx_buf:		.space 256*256*4	# texels R,G,B,A

	.globl vd_stats
vd_stats:	.space 8*4		# native, bake, approx, cpu, texup, readback
	.text

	.section .rodata
	.balign 4
	# combiner test inputs, 4 vectors, bytes R G B A
cv_t:	.byte 200,17,90,140, 33,250,128,60, 77,140,10,230, 150,60,210,20
cv_sh:	.byte 120,220,40,170, 240,90,160,30, 15,180,250,110, 90,20,70,250
cv_pr:	.byte 60,130,240,90, 180,40,100,200, 230,210,70,15, 10,100,150,125
cv_en:	.byte 250,70,20,45, 100,200,50,150, 45,15,190,240, 170,240,120,80
cv_rn:	.byte 37,190,155,99, 205,55,25,177, 130,160,60,33, 88,12,222,144
	# color0 / color1 assignments: 0 black, 1 prim, 2 env, 3 white
cv_asg0: .byte 0,1,2,0,0,1,2,0,1,2,1,2
cv_asg1: .byte 0,0,0,1,2,2,1,3,3,3,1,2
	.set NASG, 12
	# alpha configurations: a_sel, alocal (bits 2-3, 5-6)
ca_sel:	.long 0x00, 0x04, 0x08, 0x20, 0x24, 0x28
f_one:	.float 1.0
f_half2: .float 0.5
f_tiny2: .float 0.0001
f_glo:	.float -1000.0
f_ghi:	.float 1600.0
f_32:	.float 32.0
f_1024:	.float 1024.0
f_4:	.float 4.0
	.text

	.macro VW off, src
	movl \src, \off(%ebp)
	.endm

# ------------------------------------------------------------------ entries

	.globl vd_kernel_init
vd_kernel_init:
	movl $vd_tri, rk_tri
	movl $vd_texrect, rk_texrect
	movl $vd_fillrect, rk_fillrect
	movl $vd_tload, rk_tload
	movl $1, vd_sdirty
	movl $-1, vd_ccimg
	movl $TEX_LO, tc_next
	movl $1, tc_epoch
	call vd_hwdirty
	ret

# vd_hwdirty -- forget what the chip holds (write everything again)
vd_hwdirty:
	movl $-1, %eax
	movl %eax, vh_fbzcp
	movl %eax, vh_fog
	movl %eax, vh_alpha
	movl %eax, vh_fbz
	movl %eax, vh_clipx
	movl %eax, vh_clipy
	movl %eax, vh_c0
	movl %eax, vh_c1
	movl %eax, vh_fogc
	movl %eax, vh_za
	movl %eax, vh_tmode
	movl %eax, vh_tlod
	movl %eax, vh_tbase
	ret

# vd_target -> eax = 1 when the Voodoo draws the current colour image
vd_target:
	movl cimg_addr, %eax
	cmpl vd_ccimg, %eax
	jne 1f
	movl cimg_w, %eax
	cmpl vd_ccw, %eax
	jne 1f
	movl cimg_size, %eax
	cmpl vd_ccs, %eax
	jne 1f
	movl vd_mode, %eax
	testl %eax, %eax
	jz 9f
	movl cimg_addr, %eax		# (swapped away since: claim it again)
	cmpl vd_back_addr, %eax
	jne 1f
	movl $1, %eax
9:	ret
1:	movl cimg_addr, %eax
	movl %eax, vd_ccimg
	movl cimg_w, %eax
	movl %eax, vd_ccw
	movl cimg_size, %eax
	movl %eax, vd_ccs
	movl $0, vd_mode
	cmpl $2, cimg_size		# 16 or 32 bpp
	jb 8f
	movl cimg_addr, %eax
	cmpl zimg_addr, %eax
	je 8f
	movl cimg_w, %eax
	cmpl $256, %eax
	jb 8f
	cmpl $VD_W, %eax
	ja 8f
	movl vi_regs+2*4, %ecx		# the VI's WIDTH, when set
	andl $0xFFF, %ecx
	jz 2f
	cmpl %eax, %ecx
	jne 8f
2:	movl cimg_addr, %eax
	cmpl vd_back_addr, %eax
	je 3f
	cmpl $0, vd_pending		# a finished image not shown yet: now
	je 4f
	call vd_swap
4:	call vd_seed_back		# (after CPU-shown frames)
	movl cimg_addr, %eax
	movl %eax, vd_back_addr
	movl cimg_w, %eax
	movl %eax, vd_back_w
	movl cimg_size, %eax
	movl %eax, vd_back_size
	movl $1, %ecx
	cmpl $VD_W / 2, cimg_w
	ja 5f
	incl %ecx
5:	movl %ecx, vd_scale
	movl %ecx, vt_f
	fildl vt_f
	fstps vd_fscale
	movl $1, vd_sdirty		# (the clip rectangle scales)
	movl $0, vd_rbgen
3:	movl $1, vd_mode
	movl $1, %eax
	ret
8:	xorl %eax, %eax
	ret

# vd_tri(eax, edx, ecx = RV_* vertices)
vd_tri:
	pushl %eax
	pushl %edx
	pushl %ecx
	call vd_target
	testl %eax, %eax
	popl %ecx
	popl %edx
	popl %eax
	jz .Lcpu_tri
	pushl %ebx
	pushl %esi
	pushl %edi
	pushl %ebp
	movl %eax, %esi
	movl %edx, %edi
	movl %ecx, %ebx
	movl $0, vs_copy
	call vd_prep
	testl %eax, %eax
	jnz 9f
	movl $vv, %ecx			# the three vertices, screen-scaled
	movl %esi, %eax
	call vd_vertex
	movl $vv+40, %ecx
	movl %edi, %eax
	call vd_vertex
	movl $vv+80, %ecx
	movl %ebx, %eax
	call vd_vertex
	call vd_qnorm
	call vd_planes			# -> pl_*, CF: degenerate
	jc 9f
	call vd_texplanes
	movl $3, poly_n			# polygon = the triangle
	movl vv, %eax
	movl %eax, poly
	movl vv+4, %eax
	movl %eax, poly+4
	movl vv+40, %eax
	movl %eax, poly+8
	movl vv+44, %eax
	movl %eax, poly+12
	movl vv+80, %eax
	movl %eax, poly+16
	movl vv+84, %eax
	movl %eax, poly+20
	call vd_emit_poly
9:	popl %ebp
	popl %edi
	popl %esi
	popl %ebx
	ret
.Lcpu_tri:
	incl vd_stats+12
	jmp raster_tri

# vd_vertex(eax = RV vertex, ecx = out: x y R G B Z A S T W)
vd_vertex:
	flds RV_X(%eax)
	fmuls vd_fscale
	fstps (%ecx)
	flds RV_Y(%eax)
	fmuls vd_fscale
	fstps 4(%ecx)
	movl RV_ATTR+A_R*4(%eax), %edx
	movl %edx, 8(%ecx)
	movl RV_ATTR+A_G*4(%eax), %edx
	movl %edx, 12(%ecx)
	movl RV_ATTR+A_B*4(%eax), %edx
	movl %edx, 16(%ecx)
	movl RV_ATTR+A_Z*4(%eax), %edx
	movl %edx, 20(%ecx)
	cmpl $0, pp_zprim		# depth from the primitive: flat
	je 1f
	fildl prim_z
	fstps 20(%ecx)
1:	movl RV_ATTR+A_A*4(%eax), %edx
	movl %edx, 24(%ecx)
	cmpl $0, vs_imod		# iterated = shade x prim / env
	je 2f
	call vd_vmod
2:	movl RV_ATTR+A_SQ*4(%eax), %edx
	movl %edx, 28(%ecx)
	movl RV_ATTR+A_TQ*4(%eax), %edx
	movl %edx, 32(%ecx)
	movl RV_ATTR+A_Q*4(%eax), %edx
	movl %edx, 36(%ecx)
	ret

# vd_vmod(ecx = vertex) -- R G B A times prim's (or env's) / 255
	.section .rodata
f_inv255: .float 0.00392156862745098
	.text
vd_vmod:
	pushl %eax
	movl $px+S_PRIM*4, %eax		# 1, 3 prim; 2, 4 env
	testl $1, vs_imod
	jnz 1f
	movl $px+S_ENV*4, %eax
1:	call 2f
	popl %eax
	ret
2:	pushl %ebx
	xorl %ebx, %ebx
3:	movzbl (%eax,%ebx), %edx	# R G B A bytes; vertex: R G B (Z) A
	movl %edx, vt_i
	fildl vt_i
	fmuls f_inv255
	movzbl vd_vmodix(%ebx), %edx
	fmuls (%ecx,%edx)
	fstps (%ecx,%edx)
	incl %ebx
	cmpl $3, %ebx			# alpha too for 3, 4
	jb 3b
	cmpl $3, vs_imod
	jb 4f
	cmpl $4, %ebx
	jb 3b
4:	popl %ebx
	ret
	.section .rodata
vd_vmodix: .byte 8, 12, 16, 24
	.text

# vd_qnorm -- S T W of the three vertices over the largest |W|, so W <= 1
# (the TMU keeps W as a fixed-point fraction: large W lose precision)
vd_qnorm:
	flds vv+36
	fabs
	flds vv+40+36
	fabs
	fcom %st(1)
	fnstsw %ax
	sahf
	jbe 1f
	fxch
1:	fstp %st(0)			# max of the first two
	flds vv+80+36
	fabs
	fcom %st(1)
	fnstsw %ax
	sahf
	jbe 2f
	fxch
2:	fstp %st(0)
	fcoms f_tiny2
	fnstsw %ax
	sahf
	jae 3f
	fstp %st(0)
	ret
3:	fld1
	fdivp				# 1 / max
	movl $vv, %ecx
	call 4f
	movl $vv+40, %ecx
	call 4f
	movl $vv+80, %ecx
	call 4f
	fstp %st(0)
	ret
4:	flds 28(%ecx)
	fmul %st(1), %st
	fstps 28(%ecx)
	flds 32(%ecx)
	fmul %st(1), %st
	fstps 32(%ecx)
	flds 36(%ecx)
	fmul %st(1), %st
	fstps 36(%ecx)
	ret

# vd_planes -- pl_b / pl_x / pl_y for the 8 attributes of vv[0..2];
# CF set when the triangle has no area
vd_planes:
	# area = (x1-x0)(y2-y0) - (x2-x0)(y1-y0)
	flds vv+40
	fsubs vv
	flds vv+84
	fsubs vv+4
	fmulp
	flds vv+80
	fsubs vv
	flds vv+44
	fsubs vv+4
	fmulp
	fsubrp
	fld %st(0)
	fabs
	fcomps f_tiny2
	fnstsw %ax
	sahf
	jae 1f
	fstp %st(0)
	stc
	ret
1:	fld1
	fdivp				# 1/area
	fstps vt_f
	xorl %ecx, %ecx
2:	# d1 = A1 - A0, d2 = A2 - A0
	flds vv+40+8(,%ecx,4)
	fsubs vv+8(,%ecx,4)
	flds vv+80+8(,%ecx,4)
	fsubs vv+8(,%ecx,4)		# d2 d1
	flds vv+84			# ddx = (d1 (y2-y0) - d2 (y1-y0)) / area
	fsubs vv+4
	fmul %st(2), %st
	flds vv+44
	fsubs vv+4
	fmul %st(2), %st
	fsubrp
	fmuls vt_f
	fstps pl_x(,%ecx,4)
	flds vv+40			# ddy = (d2 (x1-x0) - d1 (x2-x0)) / area
	fsubs vv
	fmul %st(1), %st
	flds vv+80
	fsubs vv
	fmul %st(3), %st
	fsubrp
	fmuls vt_f
	fstps pl_y(,%ecx,4)
	fstp %st(0)
	fstp %st(0)
	flds vv+8(,%ecx,4)		# base = A0 - x0 ddx - y0 ddy
	flds vv
	fmuls pl_x(,%ecx,4)
	fsubrp
	flds vv+4
	fmuls pl_y(,%ecx,4)
	fsubrp
	fstps pl_b(,%ecx,4)
	incl %ecx
	cmpl $8, %ecx
	jb 2b
	clc
	ret

# vd_texplanes -- S T W planes from s*q t*q q to the Voodoo's texture
# space: S = ((s q) k - off q + half q) mul, W = q (and the same for T)
vd_texplanes:
	cmpl $0, vs_tex
	je 9f
	movl $pl_b, %ecx
	call 1f
	movl $pl_x, %ecx
	call 1f
	movl $pl_y, %ecx
1:	flds 7*4(%ecx)			# q
	flds 5*4(%ecx)			# sq q
	fmuls vs_ks
	flds vs_half
	fsubs vs_offs
	fmul %st(2), %st
	faddp
	fmuls vs_mul
	fstps 5*4(%ecx)
	flds 6*4(%ecx)
	fmuls vs_kt
	flds vs_half
	fsubs vs_offt
	fmul %st(2), %st
	faddp
	fmuls vs_mul
	fstps 6*4(%ecx)
	fstp %st(0)
9:	ret

# ------------------------------------------------------------------ emission

# vd_emit_poly -- poly[0..poly_n) (screen x y floats) with the planes:
# clipped to the guard band when needed, then a fan of triangles
vd_emit_poly:
	pushl %ebx
	movl poly_n, %ecx		# inside the guard band?
	xorl %ebx, %ebx
1:	flds poly(,%ebx,4)
	fcoms f_glo
	fnstsw %ax
	sahf
	jb 2f
	fcomps f_ghi
	fnstsw %ax
	sahf
	ja 3f
	incl %ebx
	movl poly_n, %eax
	addl %eax, %eax
	cmpl %eax, %ebx
	jb 1b
	jmp 4f
2:	fstp %st(0)
3:	call vd_clip_guard
	cmpl $3, poly_n
	jb 9f
4:	movl $2, %ebx			# fan (0, i-1, i)
5:	cmpl poly_n, %ebx
	jae 9f
	movl $poly, %eax
	leal poly-8(,%ebx,8), %edx
	leal poly(,%ebx,8), %ecx
	call vd_emit_tri
	incl %ebx
	jmp 5b
9:	popl %ebx
	ret

# vd_clip_guard -- Sutherland-Hodgman of poly against the four guard lines
	.macro CLIPSIDE coord, bound, keep_ge
	movl $poly2, %edi
	xorl %esi, %esi			# input index
	xorl %ebx, %ebx			# output count
1:	cmpl poly_n, %esi
	jae 6f
	leal 1(%esi), %ecx		# next (cyclic)
	cmpl poly_n, %ecx
	jb 2f
	xorl %ecx, %ecx
2:	# inside(a)
	flds poly+\coord(,%esi,8)
	fcomps \bound
	fnstsw %ax
	sahf
	.if \keep_ge
	setae %dl
	.else
	setbe %dl
	.endif
	flds poly+\coord(,%ecx,8)
	fcomps \bound
	fnstsw %ax
	sahf
	.if \keep_ge
	setae %dh
	.else
	setbe %dh
	.endif
	testb %dl, %dl
	jz 3f
	movl poly(,%esi,8), %eax	# keep a
	movl %eax, (%edi)
	movl poly+4(,%esi,8), %eax
	movl %eax, 4(%edi)
	addl $8, %edi
	incl %ebx
3:	cmpb %dl, %dh
	je 5f
	# crossing: t = (bound - a) / (b - a), point = a + (b - a) t
	flds \bound
	fsubs poly+\coord(,%esi,8)
	flds poly+\coord(,%ecx,8)
	fsubs poly+\coord(,%esi,8)
	fdivrp				# t
	flds poly(,%ecx,8)
	fsubs poly(,%esi,8)
	fmul %st(1), %st
	fadds poly(,%esi,8)
	fstps (%edi)
	flds poly+4(,%ecx,8)
	fsubs poly+4(,%esi,8)
	fmulp
	fadds poly+4(,%esi,8)
	fstps 4(%edi)
	addl $8, %edi
	incl %ebx
5:	incl %esi
	cmpl $15, %ebx
	jb 1b
6:	movl %ebx, poly_n
	movl $poly2, %esi		# back into poly
	movl $poly, %edi
	leal (%ebx,%ebx), %ecx
	rep movsl
	.endm

vd_clip_guard:
	pushl %ebx
	pushl %esi
	pushl %edi
	CLIPSIDE 0, f_glo, 1
	CLIPSIDE 0, f_ghi, 0
	CLIPSIDE 4, f_glo, 1
	CLIPSIDE 4, f_ghi, 0
	popl %edi
	popl %esi
	popl %ebx
	ret

# vd_emit_tri(eax, edx, ecx = x y float pairs) -- sorted by y (A on top),
# starts from the planes at A, then ftriangleCMD with the area's sign
	.bss
et_v:	.space 12
	.text
vd_emit_tri:
	pushl %ebx
	pushl %esi
	pushl %edi
	pushl %ebp
	movl vd_regs, %ebp
	movl %eax, et_v
	movl %edx, et_v+4
	movl %ecx, et_v+8
	call et_sort01
	call et_sort12
	call et_sort01
	movl et_v, %esi			# A
	movl et_v+4, %edi		# B
	movl et_v+8, %ebx		# C
	flds (%edi)			# area = (xB-xA)(yC-yA) - (xC-xA)(yB-yA)
	fsubs (%esi)
	flds 4(%ebx)
	fsubs 4(%esi)
	fmulp
	flds (%ebx)
	fsubs (%esi)
	flds 4(%edi)
	fsubs 4(%esi)
	fmulp
	fsubrp
	fld %st(0)
	fabs
	fcomps f_tiny2
	fnstsw %ax
	sahf
	jb .Let_none
	fstps vt_f
	movl $31, %eax
	call vd_wait
	movl (%esi), %eax
	VW SST_fvertexAx, %eax
	movl 4(%esi), %eax
	VW SST_fvertexAy, %eax
	movl (%edi), %eax
	VW SST_fvertexBx, %eax
	movl 4(%edi), %eax
	VW SST_fvertexBy, %eax
	movl (%ebx), %eax
	VW SST_fvertexCx, %eax
	movl 4(%ebx), %eax
	VW SST_fvertexCy, %eax
	xorl %ecx, %ecx
1:	flds pl_x(,%ecx,4)		# start = b + xA dx + yA dy
	fmuls (%esi)
	fadds pl_b(,%ecx,4)
	flds pl_y(,%ecx,4)
	fmuls 4(%esi)
	faddp
	fstps SST_fstartR(%ebp,%ecx,4)
	movl pl_x(,%ecx,4), %eax
	movl %eax, SST_fdRdX(%ebp,%ecx,4)
	movl pl_y(,%ecx,4), %eax
	movl %eax, SST_fdRdY(%ebp,%ecx,4)
	incl %ecx
	cmpl $8, %ecx
	jb 1b
	movl vt_f, %eax
	VW SST_ftriangleCMD, %eax
	movl $1, vd_pending
	movl $0, vd_rbgen
	jmp 9f
.Let_none:
	fstp %st(0)
	fstp %st(0)
9:	popl %ebp
	popl %edi
	popl %esi
	popl %ebx
	ret
et_sort01:
	movl et_v, %eax
	movl et_v+4, %edx
	flds 4(%edx)
	fcomps 4(%eax)
	fnstsw %ax
	sahf
	jae 1f
	movl et_v, %eax
	movl %edx, et_v
	movl %eax, et_v+4
1:	ret
et_sort12:
	movl et_v+4, %eax
	movl et_v+8, %edx
	flds 4(%edx)
	fcomps 4(%eax)
	fnstsw %ax
	sahf
	jae 1f
	movl et_v+4, %eax
	movl %edx, et_v+4
	movl %eax, et_v+8
1:	ret

# ------------------------------------------------------------------ rectangles

# vd_rect(eax=x0, edx=y0, ecx=x1, [esp+4]=y1; N64 pixels, exclusive) --
# poly = the rectangle on screen
vd_rect:
	imull vd_scale, %eax
	imull vd_scale, %edx
	imull vd_scale, %ecx
	movl %eax, vt_f
	fildl vt_f
	fsts poly
	fstps poly+24
	movl %ecx, vt_f
	fildl vt_f
	fsts poly+8
	fstps poly+16
	movl %edx, vt_f
	fildl vt_f
	fsts poly+4
	fstps poly+12
	movl 4(%esp), %eax
	imull vd_scale, %eax
	movl %eax, vt_f
	fildl vt_f
	fsts poly+20
	fstps poly+28
	movl $4, poly_n
	ret

# vd_flatplanes -- shade 0, Z = prim_z, S T = 0, W = 1
vd_flatplanes:
	xorl %eax, %eax
	movl $24, %ecx
	movl $pl_b, %edx
1:	movl %eax, (%edx)
	addl $4, %edx
	decl %ecx
	jnz 1b
	fildl prim_z
	fstps pl_b+3*4
	movl f_one, %eax
	movl %eax, pl_b+7*4
	ret

# vd_fillrect([esp+4]=uly, ulx, lry, lrx in pixels)
vd_fillrect:
	cmpl $0, pp_dirty
	je 1f
	call pp_setup
	movl $1, vd_sdirty
1:	movl cimg_addr, %eax		# clearing the depth image
	cmpl zimg_addr, %eax
	jne 2f
	cmpl $3, pp_cycle
	jne 2f
	cmpl $-1, vd_back_addr
	je .Lcpu_fill
	pushl %ebx
	movl 20(%esp), %eax		# lrx, lry inclusive
	incl %eax
	movl 16(%esp), %ebx
	incl %ebx
	movl 12(%esp), %ecx		# ulx
	movl 8(%esp), %edx		# uly
	pushl $0xFFFF
	pushl $FBZ_ZW | FBZ_BACK
	call vd_fastfill
	addl $8, %esp
	popl %ebx
	jmp .Lcpu_fill			# (RDRAM and the CPU's own too)
2:	call vd_target
	testl %eax, %eax
	jz .Lcpu_fill
	cmpl $3, pp_cycle
	jne 3f
	pushl %ebx			# fill mode: colour fast fill
	movl fill_color, %eax
	cmpl $3, cimg_size
	je 4f
	shrl $16, %eax			# RGBA5551 (the even pixel)
	movl %eax, %edx
	shrl $11, %edx
	andl $31, %edx
	shll $19, %edx			# r << 16 (x8)
	movl %eax, %ecx
	shrl $6, %ecx
	andl $31, %ecx
	shll $11, %ecx			# g << 8 (x8)
	orl %ecx, %edx
	shrl $1, %eax
	andl $31, %eax
	shll $3, %eax
	orl %edx, %eax
	jmp 5f
4:	shrl $8, %eax			# RGBA8888 -> RGB
5:	pushl %eax			# color1
	movl $1, %eax
	call vd_wait
	popl %eax
	movl vd_regs, %edx
	movl %eax, SST_color1(%edx)
	movl $-1, vh_c1
	movl 20(%esp), %eax
	incl %eax
	movl 16(%esp), %ebx
	incl %ebx
	movl 12(%esp), %ecx
	movl 8(%esp), %edx
	pushl $0
	pushl $FBZ_RGBW | FBZ_BACK
	call vd_fastfill
	addl $8, %esp
	movl $1, vd_pending
	movl $0, vd_rbgen
	popl %ebx
	ret
3:	pushl %ebx			# 1/2-cycle: a flat shaded rectangle
	pushl %esi
	pushl %edi
	pushl %ebp
	movl $0, vs_copy
	call vd_prep
	testl %eax, %eax
	jnz 9f
	call vd_flatplanes
	movl 28(%esp), %eax		# lry
	movl 32(%esp), %ecx		# lrx
	cmpl $2, pp_cycle		# (copy mode: lower right inclusive)
	jb 4f
	incl %eax
	incl %ecx
4:	pushl %eax
	movl 28(%esp), %eax		# ulx (+4: the push)
	movl 24(%esp), %edx		# uly
	call vd_rect
	addl $4, %esp
	call vd_emit_poly
9:	popl %ebp
	popl %edi
	popl %esi
	popl %ebx
	ret
.Lcpu_fill:
	jmp raster_fillrect

# vd_fastfill(ecx=x0, edx=y0, eax=x1, ebx=y1 N64 pixels; [esp+4]=fbzMode,
# [esp+8]=zaColor) -- fill the rectangle, within the scissor
vd_fastfill:
	pushl %esi
	pushl %edi
	pushl %ebp
	movl vd_regs, %ebp
	cmpl sc_x0, %ecx		# clamp to the scissor
	jge 1f
	movl sc_x0, %ecx
1:	cmpl sc_y0, %edx
	jge 1f
	movl sc_y0, %edx
1:	cmpl sc_x1, %eax
	jle 1f
	movl sc_x1, %eax
1:	cmpl sc_y1, %ebx
	jle 1f
	movl sc_y1, %ebx
1:	imull vd_scale, %ecx		# to the screen, clamped to it
	imull vd_scale, %edx
	imull vd_scale, %eax
	imull vd_scale, %ebx
	cmpl $VD_W, %eax
	jle 1f
	movl $VD_W, %eax
1:	cmpl $VD_H, %ebx
	jle 1f
	movl $VD_H, %ebx
1:	cmpl %ecx, %eax
	jle 9f
	cmpl %edx, %ebx
	jle 9f
	shll $16, %ecx
	orl %eax, %ecx
	shll $16, %edx
	orl %ebx, %edx
	pushl %ecx
	pushl %edx
	movl $6, %eax
	call vd_wait
	popl %edx
	popl %ecx
	VW SST_clipLeftRight, %ecx
	VW SST_clipLowYHighY, %edx
	movl 16(%esp), %eax
	VW SST_fbzMode, %eax
	movl 20(%esp), %eax
	VW SST_zaColor, %eax
	VW SST_fastfillCMD, $0
	movl $-1, vh_clipx
	movl $-1, vh_clipy
	movl $-1, vh_fbz
	movl $-1, vh_za
9:	popl %ebp
	popl %edi
	popl %esi
	ret

# vd_texrect([esp+4]=uly, ulx, lry, lrx (10.2), tile, flip)
	.bss
tr_x0:	.space 4
tr_y0:	.space 4
tr_s:	.space 4			# floats: s, t at the first pixel, steps
tr_t:	.space 4
tr_ds:	.space 4
tr_dt:	.space 4
	.text
vd_texrect:
	call vd_target
	testl %eax, %eax
	jz .Lcpu_texrect
	movl 20(%esp), %eax		# tile
	cmpl pp_tile, %eax
	je 1f
	movl %eax, pp_tile
	movl $1, pp_dirty
1:	cmpl $0, pp_dirty
	je 2f
	call pp_setup
	movl $1, vd_sdirty
2:	cmpl $3, pp_cycle		# (fill mode: no texture rectangles)
	je 8f
	pushl %ebx
	pushl %esi
	pushl %edi
	pushl %ebp
	xorl %eax, %eax
	cmpl $2, pp_cycle
	sete %al
	movl %eax, vs_copy
	movl rdp_half1, %eax		# s, t: s10.5
	sarl $16, %eax
	movl %eax, vt_f
	fildl vt_f
	fdivs f_32
	fstps tr_s
	movswl rdp_half1, %eax
	movl %eax, vt_f
	fildl vt_f
	fdivs f_32
	fstps tr_t
	movl rdp_half2, %eax		# dsdx, dtdy: s5.10
	sarl $16, %eax
	movl %eax, vt_f
	fildl vt_f
	fdivs f_1024
	cmpl $0, vs_copy		# copy mode moves 4 texels per step
	je 3f
	fdivs f_4
3:	fstps tr_ds
	movswl rdp_half2, %eax
	movl %eax, vt_f
	fildl vt_f
	fdivs f_1024
	fstps tr_dt
	movl 24(%esp), %eax		# ulx, uly (pixels)
	shrl $2, %eax
	movl %eax, tr_x0
	movl 20(%esp), %eax
	shrl $2, %eax
	movl %eax, tr_y0
	movl 28(%esp), %ebx		# the rectangle: lry, lrx (exclusive;
	shrl $2, %ebx			# copy mode: inclusive)
	movl 32(%esp), %ecx
	shrl $2, %ecx
	cmpl $2, pp_cycle
	jb 4f
	incl %ecx
	incl %ebx
4:	movl %ecx, tr_x1
	movl %ebx, tr_y1
	call vd_flatplanes
	# s, t planes: at a screen pixel centre X + .5 the N64 pixel is
	# (X + .5) / scale - .5, so s = s0 + ((X + .5) / scale - .5 - x0) ds
	cmpl $0, 40(%esp)		# flip: s along y, t along x
	je 5f
	call vd_flipfix
	jmp 6f
5:	call vd_tr_planes
6:	movl $pl_b, %esi		# keep the raw S T W planes
	movl $tr_raw, %edi
	call tr_copy
	movl $0, tx_ws
	cmpl $0, 40(%esp)		# wide clamped textures: in strips of 120
	jne 7f				# texels, each its own texture window
	call tr_chunks
	jnc 9f
7:	call vd_prep			# one piece
	testl %eax, %eax
	jnz 9f
	call vd_texplanes
	movl tr_y1, %eax
	pushl %eax
	movl tr_x0, %eax
	movl tr_y0, %edx
	movl tr_x1, %ecx
	call vd_rect
	addl $4, %esp
	call vd_emit_poly
9:	movl $0, tx_ws
	popl %ebp
	popl %edi
	popl %esi
	popl %ebx
8:	ret

	.bss
tr_x1:	.space 4
tr_y1:	.space 4
tr_raw:	.space 9*4			# S T W: base, d/dx, d/dy
tr_ks:	.space 4
tr_off:	.space 4
tr_c:	.space 4
tr_xa:	.space 4
tr_xb:	.space 4
tr_fx0:	.space 4
tr_fx1:	.space 4
	.globl tx_ws
tx_ws:	.space 4			# texture window: first texel along s
tx_win:	.space 4			# windowed (128 texels along s)
	.text

# tr_copy(esi = planes, edi = 9 floats) / tr_back: S T W planes out / in
tr_copy:
	movl 20(%esi), %eax
	movl %eax, (%edi)
	movl 24(%esi), %eax
	movl %eax, 4(%edi)
	movl 28(%esi), %eax
	movl %eax, 8(%edi)
	movl 52(%esi), %eax
	movl %eax, 12(%edi)
	movl 56(%esi), %eax
	movl %eax, 16(%edi)
	movl 60(%esi), %eax
	movl %eax, 20(%edi)
	movl 84(%esi), %eax
	movl %eax, 24(%edi)
	movl 88(%esi), %eax
	movl %eax, 28(%edi)
	movl 92(%esi), %eax
	movl %eax, 32(%edi)
	ret
tr_back:
	pushl %esi
	pushl %edi
	movl $tr_raw, %esi
	movl $pl_b, %edi
	movl (%esi), %eax
	movl %eax, 20(%edi)
	movl 4(%esi), %eax
	movl %eax, 24(%edi)
	movl 8(%esi), %eax
	movl %eax, 28(%edi)
	movl 12(%esi), %eax
	movl %eax, 52(%edi)
	movl 16(%esi), %eax
	movl %eax, 56(%edi)
	movl 20(%esi), %eax
	movl %eax, 60(%edi)
	movl 24(%esi), %eax
	movl %eax, 84(%edi)
	movl 28(%esi), %eax
	movl %eax, 88(%edi)
	movl 32(%esi), %eax
	movl %eax, 92(%edi)
	popl %edi
	popl %esi
	ret

# tr_chunks -- a texture rectangle whose tile is clamped along s and
# wider than 128 texels, drawn in screen strips of 120 texels, each with
# a 128-texel texture window from 4 texels before it (Voodoo textures stop
# at 256, and 8:1 aspect would make short strips tall).  CF set when it
# does not apply (draw in one piece), else done.
tr_chunks:
	movl pp_t0, %esi		# the tile (as vd_texture picks it)
	cmpl $0, pp_tex0
	jne 1f
	movl pp_t1, %esi
1:	cmpl $0, pp_tex0
	jne 2f
	cmpl $0, pp_tex1
	jne 2f
	cmpl $0, vs_copy
	je .Ltc_no
2:	testb $2, T_CMS(%esi)		# clamped along s (bit 1, or no mask)
	jnz 3f
	cmpb $0, T_MASKS(%esi)
	jne .Ltc_no
3:	cmpl $128, T_CLAMPS(%esi)
	jl .Ltc_no
	flds pl_x+5*4			# s must change along x
	fabs
	fcomps f_tiny2
	fnstsw %ax
	sahf
	jb .Ltc_no
	# tile s at screen position X: s_tile = (b + X x) ks - off, so the X
	# where s_tile = v is ((v + off) / ks - b) / x
	movl $1, %eax			# ks, off as vd_texxform makes them
	cmpl $0, vs_copy
	jne 4f
	movzbl T_SHIFTS(%esi), %eax
	call tx_shiftk
	fstps tr_ks
	fildl T_ULS(%esi)
	fdivs f_4
	fstps tr_off
	jmp 5f
4:	fld1
	fstps tr_ks
	movl T_ULS(%esi), %eax
	shrl $2, %eax
	movl %eax, vt_f
	fildl vt_f
	fstps tr_off
5:	movl tr_x0, %eax		# the rectangle on screen (floats)
	imull vd_scale, %eax
	movl %eax, vt_f
	fildl vt_f
	fstps tr_fx0
	movl tr_x1, %eax
	imull vd_scale, %eax
	movl %eax, vt_f
	fildl vt_f
	fstps tr_fx1
	movl $0, tr_c
	movl $1, tx_win
.Ltc_loop:
	movl tr_c, %eax			# chunk c: s_tile in [120c, 120c + 120)
	imull $120, %eax
	cmpl T_CLAMPS(%esi), %eax
	jg .Ltc_done
	call tr_xofs			# st0 = X at s = 120c
	fstps tr_xa
	addl $120, %eax
	call tr_xofs
	fstps tr_xb
	flds tr_xa			# order them (s may fall along x)
	fcomps tr_xb
	fnstsw %ax
	sahf
	jbe 6f
	movl tr_xa, %eax
	movl tr_xb, %edx
	movl %edx, tr_xa
	movl %eax, tr_xb
6:	cmpl $0, tr_c			# the first and last chunks reach the edges
	jne 61f
	call tr_lowend
61:	movl tr_c, %eax
	incl %eax
	imull $120, %eax
	cmpl T_CLAMPS(%esi), %eax
	jle 62f
	call tr_highend
62:	flds tr_xa			# clip to the rectangle
	fcoms tr_fx0
	fnstsw %ax
	sahf
	jae 7f
	fstp %st(0)
	flds tr_fx0
7:	fstps tr_xa
	flds tr_xb
	fcoms tr_fx1
	fnstsw %ax
	sahf
	jbe 8f
	fstp %st(0)
	flds tr_fx1
8:	fsts tr_xb
	fcomps tr_xa
	fnstsw %ax
	sahf
	jbe .Ltc_next			# empty
	movl tr_c, %eax			# window: from 120c - 4
	imull $120, %eax
	subl $4, %eax
	jns 9f
	xorl %eax, %eax
9:	movl %eax, tx_ws
	.ifdef DEBUG
	cmpl $1, vd_dbg
	jne 91f
	DMSG "strip c "
	DHEX tr_c
	DMSG " xa "
	DHEX tr_xa
	DMSG " xb "
	DHEX tr_xb
	DMSG " ws "
	DHEX tx_ws
	DMSG " ds "
	DHEX pl_x+5*4
	DMSG " b "
	DHEX pl_b+5*4
	DMSG " off "
	DHEX tr_off
	DMSG " cp "
	DHEX vs_copy
	DNL
91:
	.endif
	pushl %esi
	call vd_prep
	popl %esi
	testl %eax, %eax
	jnz .Ltc_done
	call tr_back
	call vd_texplanes
	movl tr_y0, %eax		# the strip
	imull vd_scale, %eax
	movl %eax, vt_f
	fildl vt_f
	fsts poly+4
	fstps poly+12
	movl tr_y1, %eax
	imull vd_scale, %eax
	movl %eax, vt_f
	fildl vt_f
	fsts poly+20
	fstps poly+28
	movl tr_xa, %eax
	movl %eax, poly
	movl %eax, poly+24
	movl tr_xb, %eax
	movl %eax, poly+8
	movl %eax, poly+16
	movl $4, poly_n
	pushl %esi
	call vd_emit_poly
	popl %esi
.Ltc_next:
	incl tr_c
	jmp .Ltc_loop
.Ltc_done:
	movl $0, tx_win
	clc
	ret
.Ltc_no:
	movl $0, tx_win
	stc
	ret

# the first / last chunk: extend its screen range to the far edges (texels
# outside the tile clamp to its edge anyway)
tr_lowend:
	flds tr_raw+12
	ftst
	fnstsw %ax
	sahf
	fstp %st(0)
	jb 1f
	movl f_glo, %eax		# s grows with X: from the left
	movl %eax, tr_xa
	ret
1:	movl f_ghi, %eax		# s falls with X: to the right
	movl %eax, tr_xb
	ret
tr_highend:
	flds tr_raw+12
	ftst
	fnstsw %ax
	sahf
	fstp %st(0)
	jb 1f
	movl f_ghi, %eax
	movl %eax, tr_xb
	ret
1:	movl f_glo, %eax
	movl %eax, tr_xa
	ret

# tr_xofs(eax = s_tile, integer) -> st0 = screen X where the rectangle's
# s reaches it (eax kept)
tr_xofs:
	movl %eax, vt_f
	fildl vt_f
	fadds tr_off
	fdivs tr_ks
	fsubs tr_raw			# the raw S plane: s = b + X x
	fdivs tr_raw+12
	ret

.Lcpu_texrect:
	jmp raster_texrect

# vd_tr_planes -- texture rectangle: S along x (from x0), T along y
vd_tr_planes:
	flds tr_ds
	fdivs vd_fscale
	fstps pl_x+5*4
	fildl tr_x0
	fadds f_half2
	fmuls tr_ds
	fsubrs tr_s
	fstps pl_b+5*4
	flds tr_dt
	fdivs vd_fscale
	fstps pl_y+6*4
	fildl tr_y0
	fadds f_half2
	fmuls tr_dt
	fsubrs tr_t
	fstps pl_b+6*4
	ret

# vd_flipfix -- flipped texture rectangle: S along y (from y0), T along x
vd_flipfix:
	flds tr_ds			# S along y
	fdivs vd_fscale
	fstps pl_y+5*4
	fildl tr_y0
	fadds f_half2
	fmuls tr_ds
	fsubrs tr_s
	fstps pl_b+5*4
	flds tr_dt			# T along x
	fdivs vd_fscale
	fstps pl_x+6*4
	fildl tr_x0
	fadds f_half2
	fmuls tr_dt
	fsubrs tr_t
	fstps pl_b+6*4
	ret

# ------------------------------------------------------------------ read-back

# vd_tload -- a TMEM load from timg_addr follows: if it reads the image
# the Voodoo draws or shows, copy that to RDRAM first.  All registers kept.
vd_tload:
	pushal
	incl vd_texgen
	movl timg_addr, %ebx
	cmpl $0, vd_pending
	je 1f
	cmpl $0, vd_rbgen
	jne 1f
	movl vd_back_addr, %edx
	movl vd_back_w, %ecx
	movl vd_back_size, %esi
	call vd_inimage
	jnc 1f
	movl $0x40, %eax		# read the back buffer
	call vd_readback
	movl $1, vd_rbgen
	jmp 9f
1:	cmpl $-1, vd_front_addr
	je 9f
	cmpl $0, vd_rbfront
	jne 9f
	movl vd_front_addr, %edx
	movl vd_front_w, %ecx
	movl vd_front_size, %esi
	call vd_inimage
	jnc 9f
	xorl %eax, %eax			# the front buffer
	call vd_readback
	movl $1, vd_rbfront
9:	popal
	ret

# vd_inimage(ebx=address, edx=image, ecx=width, esi=size 2/3) -> CF set
# when the address is inside the image (height 3/4 of the width)
vd_inimage:
	movl %ebx, %eax
	subl %edx, %eax
	jb 1f
	movl %ecx, %edx			# bytes = w * (w * 3 / 4) * bpp
	imull $3, %edx
	shrl $2, %edx
	imull %ecx, %edx
	cmpl $3, %esi
	jne 2f
	addl %edx, %edx
2:	addl %edx, %edx
	cmpl %edx, %eax
	ret				# CF = below the end
1:	clc
	ret

# vd_readback(eax = lfbMode read select, edx = RDRAM image, ecx = width,
# esi = size) -- the Voodoo image to RDRAM, one pixel per N64 pixel
	.bss
rb_dst:	.space 4
rb_w:	.space 4
rb_h:	.space 4
rb_y:	.space 4
rb_sc:	.space 4
	.text
vd_readback:
	incl vd_stats+20
	movl %edx, rb_dst
	movl %ecx, rb_w
	imull $3, %ecx
	shrl $2, %ecx
	movl %ecx, rb_h
	movl $1, %ecx
	cmpl $VD_W / 2, rb_w
	ja 1f
	incl %ecx
1:	movl %ecx, rb_sc
	call vd_setlfb			# 565 (reads are raw 16 bit)
	call vd_idle
	movl $0, rb_y
.Lrb_row:
	movl rb_y, %eax
	cmpl rb_h, %eax
	jae .Lrb_done
	imull rb_sc, %eax		# screen row
	cmpl $VD_H, %eax
	jae .Lrb_done
	shll $11, %eax
	addl vd_regs, %eax
	addl $SST_LFB, %eax
	movl %eax, %edi			# LFB row
	xorl %ebx, %ebx			# x
2:	cmpl rb_w, %ebx
	jae 5f
	movl %ebx, %eax
	imull rb_sc, %eax		# screen x
	cmpl $VD_W, %eax
	jae 5f
	movl %eax, %ecx
	andl $~1, %eax
	movl (%edi,%eax,2), %eax	# two pixels
	testl $1, %ecx
	jz 3f
	shrl $16, %eax
3:	andl $0xFFFF, %eax		# 565 -> 5551 / 8888
	cmpl $3, %esi
	je 4f
	movl %eax, %edx
	andl $0xFFC0, %eax		# r5 g5 (top of g6)
	andl $0x1F, %edx
	leal 1(%eax,%edx,2), %eax	# b5 << 1, coverage
	movl rb_y, %edx
	imull rb_w, %edx
	addl %ebx, %edx
	addl %edx, %edx
	addl rb_dst, %edx
	xorl $2, %edx
	andl $RDRAM_MASK, %edx
	movw %ax, rdram(%edx)
	jmp 6f
4:	movl %eax, %edx			# 565 -> R<<24 | G<<16 | B<<8 | 255
	shrl $11, %edx
	shll $27, %edx
	movl %eax, %ecx
	shrl $5, %ecx
	andl $0x3F, %ecx
	shll $18, %ecx
	orl %ecx, %edx
	andl $0x1F, %eax
	shll $11, %eax
	orl %edx, %eax
	orl $0xFF, %eax
	movl rb_y, %edx
	imull rb_w, %edx
	addl %ebx, %edx
	shll $2, %edx
	addl rb_dst, %edx
	andl $RDRAM_MASK & ~3, %edx
	movl %eax, rdram(%edx)
6:	incl %ebx
	jmp 2b
5:	incl rb_y
	jmp .Lrb_row
.Lrb_done:
	ret

# ------------------------------------------------------------------ state

# vd_prep -> eax = 0 to draw (chip state written), 1 to skip
	.bss
vs_lastcopy:	.space 4
	.text
vd_prep:
	cmpl $0, pp_dirty
	je 1f
	call pp_setup
	movl $1, vd_sdirty
1:	movl vs_copy, %eax
	cmpl $0, %eax
	jne 2f
	cmpl $2, pp_cycle		# triangles in copy / fill mode: none
	jae 8f
2:	cmpl vs_lastcopy, %eax
	je 3f
	movl %eax, vs_lastcopy
	movl $1, vd_sdirty
3:	cmpl $0, vd_sdirty
	je 4f
	call vd_derive
	movl $0, vd_sdirty
4:	cmpl $0, vs_tex
	je 5f
	call vd_texture
5:	call vd_writestate
	.ifdef DEBUG
	cmpl $1, vd_dbg
	jne 6f
	DMSG "prep omh "
	DHEX om_h
	DMSG " oml "
	DHEX om_l
	DMSG " cc "
	DHEX cc_w0
	DHEX cc_w1
	DMSG " cp "
	DHEX vs_fbzcp
	DMSG " am "
	DHEX vs_alpha
	DMSG " fbz "
	DHEX vs_fbz
	DMSG " tm "
	DHEX vs_tmode
	DMSG " copy "
	DHEX vs_copy
	DMSG " bake "
	DHEX vs_bake
	DMSG " imod "
	DHEX vs_imod
	DMSG " t0 "
	movl pp_t0, %eax
	DHEX (%eax)
	DHEX 4(%eax)
	DHEX T_SHIFTS(%eax)
	DMSG " ks "
	DHEX vs_ks
	DMSG " mul "
	DHEX vs_mul
	DMSG " lod "
	DHEX vs_tlod
	DNL
6:
	.endif
	xorl %eax, %eax
	ret
8:	movl $1, %eax
	ret

# vd_derive -- vs_* from the RDP state (pp_setup's view of it)
vd_derive:
	pushl %ebx
	pushl %esi
	movl $-1, vt_lastgen		# texture: look again
	cmpl $0, vs_copy
	je 1f
	# copy mode: texels straight through, alpha 0 skipped if compared
	movl $CP_PARAMADJ | CP_TEXTURE | 1 | (1 << 2), vs_fbzcp
	movl $0, vs_asg
	movl $0, vs_bake
	movl $1, vs_tex
	xorl %eax, %eax
	cmpl $0, pp_acmp
	je 2f
	movl $AM_TEST | (4 << 1), %eax	# alpha > 0
2:	movl %eax, vs_alpha
	movl $0, vs_fog
	movl $FBZ_CLIP | FBZ_RGBW | FBZ_BACK, vs_fbz
	movl $0, vs_za
	jmp 9f
1:	call vd_ccfind			# eax = colour path, edx = asg | bake << 8
	movl %edx, %ecx
	andl $0xFF, %ecx
	movl %ecx, vs_asg
	shrl $8, %edx
	movl %edx, %ecx
	shrl $2, %ecx
	andl $7, %ecx
	movl %ecx, vs_imod
	andl $3, %edx
	movl %edx, vs_bake
	orl $CP_PARAMADJ, %eax
	movl pp_tex0, %ecx
	orl pp_tex1, %ecx
	orl %edx, %ecx
	movl %ecx, vs_tex
	jz 3f
	orl $CP_TEXTURE, %eax
3:	movl %eax, vs_fbzcp
	# depth
	movl $FBZ_CLIP | FBZ_RGBW | FBZ_BACK | FBZ_DITHER, %eax
	movl $0, vs_za
	cmpl $0, pp_zcmp
	je 4f
	orl $FBZ_DEPTH | FBZ_ZLEQUAL, %eax
	cmpl $0, pp_zdecal
	je 5f
	orl $FBZ_ZBIAS, %eax
	movl $0xFE00, vs_za		# -0x200: decal passes 0x200 behind
5:	cmpl $0, pp_zupd
	je 6f
	orl $FBZ_ZW, %eax
	jmp 6f
4:	cmpl $0, pp_zupd
	je 6f
	orl $FBZ_DEPTH | FBZ_ZALWAYS | FBZ_ZW, %eax
6:	movl %eax, vs_fbz
	# fog: the 2-cycle first blend FOG * SHADE_A + IN * (1 - A)
	movl $0, vs_fog
	cmpl $0, pp_two
	je 7f
	cmpl $3, pp_bl			# P = fog
	jne 7f
	cmpl $2, pp_bl+4		# A = shade alpha
	jne 7f
	cmpl $0, pp_bl+8		# M = in
	jne 7f
	movl $FOG_ON | FOG_ALPHA, vs_fog
7:	# blending: the memory blend of the last cycle (2-cycle: the first
	# when it is the one reading memory)
	xorl %ebx, %ebx			# alphaMode
	cmpl $0, pp_force
	je 10f
	movl $pp_bl, %esi
	cmpl $0, pp_two
	je 8f
	movl $pp_bl+16, %esi
	call bl_mem
	cmpl $-1, %eax
	jne 11f
	movl $pp_bl, %esi
8:	call bl_mem
	cmpl $-1, %eax
	jne 11f
	xorl %eax, %eax
11:	movl %eax, %ebx
10:	# alpha as coverage without FORCE_BL: test >= 8, blend by alpha
	movl $1, %ecx			# alpha test reference
	cmpl $0, pp_cvgsel
	je 12f
	cmpl $0, pp_force
	jne 12f
	movl $8, %ecx
	orl $AM_TEST | (6 << 1), %ebx
	orl $AM_BLEND | (1 << 8) | (5 << 12), %ebx
12:	cmpl $0, pp_acmp		# alpha compare: >= max(blend alpha, 1)
	je 13f
	movzbl blend_c+3, %eax
	cmpl %ecx, %eax
	jae 14f
	movl %ecx, %eax
14:	movl %eax, %ecx
	orl $AM_TEST | (6 << 1), %ebx
13:	testl $AM_TEST, %ebx
	jz 15f
	shll $24, %ecx
	orl %ecx, %ebx
15:	movl %ebx, vs_alpha
9:	popl %esi
	popl %ebx
	ret

# bl_mem(esi = P A M B of a cycle) -> eax = alphaMode blend bits, 0 for
# none (opaque), -1 when the cycle does not blend with memory
bl_mem:
	cmpl $0, (%esi)			# P = IN, M = MEM: IN * a + MEM * b
	jne 5f
	cmpl $1, 8(%esi)
	jne 4f
	movl 4(%esi), %eax		# a
	movl $1, %ecx			# src alpha
	cmpl $3, %eax
	jne 1f
	xorl %ecx, %ecx			# zero
1:	movl 12(%esi), %edx		# b
	cmpl $0, %edx
	jne 2f
	movl $5, %edx			# 1 - a (a = 0: one)
	cmpl $3, %eax
	jne 3f
	movl $4, %edx
	jmp 3f
2:	cmpl $3, %edx
	jne 21f
	xorl %edx, %edx			# zero
	jmp 3f
21:	movl $4, %edx			# one (MEM_A taken as one)
3:	movl %ecx, %eax
	shll $8, %eax
	shll $12, %edx
	orl %edx, %eax
	orl $AM_BLEND, %eax
	ret
4:	cmpl $0, 8(%esi)		# IN with IN: no memory, opaque
	jne 9f
	xorl %eax, %eax
	ret
5:	cmpl $1, (%esi)			# P = MEM, M = IN: MEM * a + IN * b
	jne 9f
	cmpl $0, 8(%esi)
	jne 9f
	movl 12(%esi), %edx		# src factor from b
	movl $5, %ecx			# 1 - a
	cmpl $0, %edx
	je 6f
	movl $4, %ecx
	cmpl $3, %edx
	jne 6f
	xorl %ecx, %ecx
6:	movl 4(%esi), %eax		# dst factor from a
	movl $1, %edx
	cmpl $3, %eax
	jne 7f
	xorl %edx, %edx
7:	movl %ecx, %eax
	shll $8, %eax
	shll $12, %edx
	orl %edx, %eax
	orl $AM_BLEND, %eax
	ret
9:	movl $-1, %eax
	ret

# vd_writestate -- the derived state, colours and clip rectangle to the
# chip, each register only when it changed
	.macro WREG off, val, shadow
	movl \val, %eax
	cmpl \shadow, %eax
	je 1f
	movl %eax, \shadow
	movl %eax, \off(%ebp)
1:
	.endm
vd_writestate:
	pushl %ebp
	pushl %ebx
	movl vd_regs, %ebp
	movl $16, %eax
	call vd_wait
	WREG SST_fbzColorPath, vs_fbzcp, vh_fbzcp
	WREG SST_fogMode, vs_fog, vh_fog
	WREG SST_alphaMode, vs_alpha, vh_alpha
	WREG SST_fbzMode, vs_fbz, vh_fbz
	WREG SST_zaColor, vs_za, vh_za
	movl fog_c, %ebx		# R G B A bytes -> A R G B
	bswapl %ebx
	rorl $8, %ebx
	WREG SST_fogColor, %ebx, vh_fogc
	movl vs_asg, %ecx
	movzbl cv_asg0(%ecx), %eax
	call vd_asgcolor
	movl %eax, %ebx
	WREG SST_color0, %ebx, vh_c0
	movl vs_asg, %ecx
	movzbl cv_asg1(%ecx), %eax
	call vd_asgcolor
	movl %eax, %ebx
	WREG SST_color1, %ebx, vh_c1
	# clip: the scissor on screen, within the image
	movl sc_x1, %eax
	cmpl cimg_w, %eax
	jle 2f
	movl cimg_w, %eax
2:	imull vd_scale, %eax
	cmpl $VD_W, %eax
	jle 3f
	movl $VD_W, %eax
3:	movl sc_x0, %ebx
	imull vd_scale, %ebx
	shll $16, %ebx
	orl %eax, %ebx
	WREG SST_clipLeftRight, %ebx, vh_clipx
	movl sc_y1, %eax
	imull vd_scale, %eax
	cmpl $VD_H, %eax
	jle 4f
	movl $VD_H, %eax
4:	movl sc_y0, %ebx
	imull vd_scale, %ebx
	shll $16, %ebx
	orl %eax, %ebx
	WREG SST_clipLowYHighY, %ebx, vh_clipy
	cmpl $0, vs_tex
	je 5f
	WREG SST_textureMode, vs_tmode, vh_tmode
	WREG SST_tLOD, vs_tlod, vh_tlod
	WREG SST_texBaseAddr, vs_tbase, vh_tbase
5:	popl %ebx
	popl %ebp
	ret

# vd_asgcolor(eax = 0 black, 1 prim, 2 env, 3 white) -> eax = A R G B
vd_asgcolor:
	cmpl $1, %eax
	jb 1f
	je 2f
	cmpl $2, %eax
	je 3f
	movl $-1, %eax
	ret
1:	xorl %eax, %eax
	ret
2:	movl px+S_PRIM*4, %eax
	jmp 4f
3:	movl px+S_ENV*4, %eax
4:	bswapl %eax			# R G B A bytes -> A R G B
	rorl $8, %eax
	ret

# ------------------------------------------------------------------ combiner

# vd_ccfind -> eax = fbzColorPath combine bits, edx = asg | bake << 8
# (cached by the combine words and the cycle count)
vd_ccfind:
	pushl %ebx
	movl cc_w0, %eax
	movl cc_w1, %edx
	movl pp_two, %ecx
	shll $31, %ecx
	xorl %ecx, %edx
	movl %eax, cs_key0
	movl %edx, cs_key1
	movl %eax, %ebx			# index: a mix of both words
	xorl %edx, %ebx
	movl %ebx, %ecx
	shrl $13, %ecx
	xorl %ecx, %ebx
	movl %ebx, %ecx
	shrl $7, %ecx
	xorl %ecx, %ebx
	andl $NCC - 1, %ebx
	shll $4, %ebx
	testl $0x10000, cs_cache+12(%ebx)
	jz 1f
	cmpl cs_cache(%ebx), %eax
	jne 1f
	cmpl cs_cache+4(%ebx), %edx
	jne 1f
	movl cs_cache+8(%ebx), %eax
	movl cs_cache+12(%ebx), %edx
	jmp 8f
1:	pushl %ebx
	call vd_ccsearch		# eax word, edx asg | bake << 8 | approx << 9
	popl %ebx
	DMSG "vd: cc "
	DHEX cs_key0
	DMSG " "
	DHEX cs_key1
	DMSG " -> "
	DHEX %eax
	DMSG " "
	DHEX %edx
	DNL
	movl cs_key0, %ecx
	movl %ecx, cs_cache(%ebx)
	movl cs_key1, %ecx
	movl %ecx, cs_cache+4(%ebx)
	movl %eax, cs_cache+8(%ebx)
	orl $0x10000, %edx
	movl %edx, cs_cache+12(%ebx)
8:	testl $0x2000, %edx		# statistics: native, baked, approximated
	jz 2f
	incl vd_stats+8
	jmp 3f
2:	testl $0x0300, %edx
	jz 4f
	incl vd_stats+4
	jmp 3f
4:	incl vd_stats
3:	andl $0x3FFF, %edx
	popl %ebx
	ret

# vd_ccsearch -> eax = word, edx = asg | bake << 8 | approximated << 9
vd_ccsearch:
	pushl %ebx
	pushl %esi
	pushl %edi
	movl $px, %esi			# keep the real inputs
	movl $cs_pxsave, %edi
	movl $S_COUNT, %ecx
	rep movsl
	movl $0, cs_zero
.Lpass:
	movl $0, cs_mode		# 1. the whole pipeline
	call cs_expect
	call vd_vsearch
	jnc 1f
	movl $3, cs_mode		# 2. first (only) cycle free of shade?
	call cs_expect
	movl $cs_exp, %esi		# (keep it)
	movl $cs_c0, %edi
	movl $4, %ecx
	rep movsl
	movl $4, cs_mode		# (the same with other shade)
	call cs_expect
	movl $cs_exp, %esi
	movl $cs_c0, %edi
	movl $4, %ecx
	repe cmpsl
	jne 3f
	movl $1, %ebx			# bake the first cycle into the texture
	movl $1, cs_mode		# and search the second on it
	cmpl $0, pp_two
	jne 2f
	movl $2, %ebx			# 1-cycle: bake it all
	movl $2, cs_mode
2:	call cs_expect
	call vd_vsearch
	jc 3f
	shll $8, %ebx
	orl %ebx, %edx
	jmp 1f
3:	cmpl $0, pp_two			# 2-cycle with no shade at all: bake
	je 32f				# both cycles into the texture
	movl $0, cs_mode
	call cs_expect
	movl $cs_exp, %esi
	movl $cs_c0, %edi
	movl $4, %ecx
	rep movsl
	movl $5, cs_mode
	call cs_expect
	movl $cs_exp, %esi
	movl $cs_c0, %edi
	movl $4, %ecx
	repe cmpsl
	jne 32f
	movl $2, cs_mode
	call cs_expect
	call vd_vsearch
	jc 32f
	orl $3 << 8, %edx
	jmp 1f
32:	cmpl $0, cs_zero		# again with the constants the Voodoo
	jne 31f				# cannot have (prim LOD fraction, K4 K5,
	movl $1, cs_zero		# keys, noise) taken as 0
	jmp .Lpass
31:	movl $1 | (1 << 2) | (1 << 10) | (1 << 13) | (1 << 19) | (1 << 22), %eax
	cmpl $0, pp_tex0		# approximate: texel * shade, or shade
	jne 4f
	cmpl $0, pp_tex1
	jne 4f
	xorl %eax, %eax
4:	movl $0x2000, %edx
	DMSG "vd: no map for cc "
	DHEX cc_w0
	DHEX cc_w1
	DMSG " two "
	DHEX pp_two
	DNL
1:	cmpl $0, cs_zero		# (an approximation: counted so)
	je 11f
	orl $0x2000, %edx
11:	pushl %eax
	pushl %edx
	movl $cs_pxsave, %esi
	movl $px, %edi
	movl $S_COUNT, %ecx
	rep movsl
	popl %edx
	popl %eax
	popl %edi
	popl %esi
	popl %ebx
	ret

# cs_expect -- cs_exp[v] = the N64 result for the 4 test vectors
# (cs_mode 0 both cycles, 1 cycle 2 on COMB = texel, 2 the texel, 3 cycle
# 1 alone, 4 cycle 1 alone with other shade, 5 both with other shade)
	.macro BCAST src, dst
	movzbl \src+3, %eax
	imull $0x01010101, %eax
	movl %eax, \dst
	.endm
cs_expect:
	pushl %ebx
	pushl %esi
	xorl %ebx, %ebx
1:	movl cv_t(,%ebx,4), %eax
	movl %eax, px+S_T0*4
	movl %eax, px+S_T1*4
	shrl $24, %eax
	imull $0x01010101, %eax
	movl %eax, px+S_T0A*4
	movl %eax, px+S_T1A*4
	movl %ebx, %ecx
	cmpl $4, cs_mode		# 4, 5: other shade
	jb 2f
	incl %ecx
	andl $3, %ecx
2:	movl cv_sh(,%ecx,4), %eax
	movl %eax, px+S_SHADE*4
	shrl $24, %eax
	imull $0x01010101, %eax
	movl %eax, px+S_SHADEA*4
	movl cv_pr(,%ebx,4), %eax
	movl %eax, px+S_PRIM*4
	shrl $24, %eax
	imull $0x01010101, %eax
	movl %eax, px+S_PRIMA*4
	movl cv_en(,%ebx,4), %eax
	movl %eax, px+S_ENV*4
	shrl $24, %eax
	imull $0x01010101, %eax
	movl %eax, px+S_ENVA*4
	movl cv_rn(,%ebx,4), %eax	# what the Voodoo has no input for
	movl %eax, px+S_COMB*4
	movl %eax, px+S_PLODF*4
	shrl $24, %eax
	imull $0x01010101, %eax
	movl %eax, px+S_CMBA*4
	leal 1(%ebx), %ecx
	andl $3, %ecx
	movl cv_rn(,%ecx,4), %eax
	movl %eax, px+S_NOISE*4
	movl %eax, px+S_K4*4
	leal 2(%ebx), %ecx
	andl $3, %ecx
	movl cv_rn(,%ecx,4), %eax
	movl %eax, px+S_KEYC*4
	movl %eax, px+S_K5*4
	leal 3(%ebx), %ecx
	andl $3, %ecx
	movl cv_rn(,%ecx,4), %eax
	movl %eax, px+S_KEYS*4
	movl $0, px+S_LODF*4		# no mipmaps: LOD fraction 0
	cmpl $0, cs_zero
	je 9f
	xorl %eax, %eax
	movl %eax, px+S_PLODF*4
	movl %eax, px+S_K4*4
	movl %eax, px+S_K5*4
	movl %eax, px+S_KEYC*4
	movl %eax, px+S_KEYS*4
	movl %eax, px+S_NOISE*4
9:
	movl cs_mode, %eax
	cmpl $2, %eax
	je 5f
	cmpl $1, %eax
	je 4f
	movl $pp_cc, %esi		# cycle 1
	call cc_eval
	cmpl $3, cs_mode		# 3, 4: cycle 1 alone
	je 6f
	cmpl $4, cs_mode
	je 6f
	cmpl $0, pp_two
	je 6f
	jmp 7f
4:	movl cv_t(,%ebx,4), %eax	# COMB = the (baked) texel
	movl %eax, px+S_COMB*4
	shrl $24, %eax
	imull $0x01010101, %eax
	movl %eax, px+S_CMBA*4
7:	movl $pp_cc+32, %esi		# cycle 2
	call cc_eval
6:	movl px+S_COMB*4, %eax
	jmp 8f
5:	movl cv_t(,%ebx,4), %eax
8:	movl %eax, cs_exp(,%ebx,4)
	incl %ebx
	cmpl $4, %ebx
	jb 1b
	popl %esi
	popl %ebx
	ret

# vd_vsearch -> CF clear and eax = word, edx = asg when a Voodoo colour
# path gives cs_exp on all four vectors (86Box's combine equations)
	.bss
vs_ai:		.space 4		# loop counters
vs_cw:		.space 4
	.text
vd_vsearch:
	pushl %ebx
	pushl %esi
	pushl %edi
	pushl %ebp
	movl $0, cs_imod		# iterated colour: shade, shade x prim, x env
.Limod:
	xorl %ebx, %ebx
0:	movl cv_sh(,%ebx,4), %eax
	cmpl $0, cs_imod
	je 3f
	movl %ebx, %ecx			# x prim / env per channel (/ 255)
	movl cv_pr(,%ebx,4), %edx
	testl $1, cs_imod
	jnz 1f
	movl cv_en(,%ebx,4), %edx
1:	cmpl $3, cs_imod		# 1, 2: colour only (alpha x 1)
	jae 2f
	orl $0xFF000000, %edx
2:	call cs_mul4
3:	movl %eax, cs_sh(,%ebx,4)
	incl %ebx
	cmpl $4, %ebx
	jb 0b
	xorl %ebp, %ebp			# assignment
.Lasg:
	cmpl $NASG, %ebp
	jae .Lnext_imod
	xorl %ebx, %ebx			# color0 / color1 per vector
1:	movzbl cv_asg0(%ebp), %eax
	call cs_asgv
	movl %eax, cs_c0(,%ebx,4)
	movzbl cv_asg1(%ebp), %eax
	call cs_asgv
	movl %eax, cs_c1(,%ebx,4)
	incl %ebx
	cmpl $4, %ebx
	jb 1b
	# alpha: per (a_sel, alocal) the first configuration that matches
	xorl %esi, %esi			# found count
	movl $0, vs_ai
2:	movl vs_ai, %eax
	movl $-1, cs_aok(,%eax,4)
	movl ca_sel(,%eax,4), %ecx
	xorl %edi, %edi			# fields: inv add zero sub msel(2b) rev
3:	movl %ecx, %ebx
	testl $1, %edi			# rev
	jz 4f
	orl $1 << 22, %ebx
4:	movl %edi, %eax			# msel 0 1 2 4
	shrl $1, %eax
	andl $3, %eax
	cmpl $3, %eax
	jne 5f
	movl $4, %eax
5:	shll $19, %eax
	orl %eax, %ebx
	testl $8, %edi			# sub
	jz 6f
	orl $1 << 18, %ebx
6:	testl $16, %edi			# zero other
	jz 7f
	orl $1 << 17, %ebx
7:	testl $32, %edi			# add alocal
	jz 71f
	orl $1 << 23, %ebx
71:	testl $64, %edi			# invert
	jz 72f
	orl $1 << 25, %ebx
72:	call cs_atest
	jnc 73f
	movl vs_ai, %eax
	movl %ebx, cs_aok(,%eax,4)
	incl %esi
	jmp 74f
73:	incl %edi
	cmpl $128, %edi
	jb 3b
74:	incl vs_ai
	cmpl $6, vs_ai
	jb 2b
	testl %esi, %esi
	jz .Lnext_asg
	# colour: every configuration with every alpha one found
	xorl %edi, %edi			# fields: inv add(2b) zero sub rgb(2b) local msel(3b) rev
.Lcol:
	movl %edi, %eax			# rgb_sel 0..2
	shrl $5, %eax
	andl $3, %eax
	cmpl $3, %eax
	je .Lcnext
	movl %edi, %ecx			# msel 0..4 (5 on a Voodoo 2)
	shrl $1, %ecx
	andl $7, %ecx
	cmpl $5, %ecx
	ja .Lcnext
	jb 8f
	cmpl $2, vd_type
	jne .Lcnext
8:	movl %edi, %edx			# add 0..2
	shrl $9, %edx
	andl $3, %edx
	cmpl $3, %edx
	je .Lcnext
	movl %eax, %ebx			# build the colour bits
	movl %ecx, %eax
	shll $10, %eax
	orl %eax, %ebx
	shll $14, %edx
	orl %edx, %ebx
	testl $1, %edi
	jz 9f
	orl $1 << 13, %ebx		# rev
9:	testl $16, %edi
	jz 10f
	orl $1 << 4, %ebx		# local = color0
10:	testl $128, %edi
	jz 11f
	orl $1 << 9, %ebx		# sub
11:	testl $256, %edi
	jz 12f
	orl $1 << 8, %ebx		# zero other
12:	testl $2048, %edi
	jz 13f
	orl $1 << 16, %ebx		# invert
13:	movl %ebx, vs_cw
	xorl %esi, %esi			# alpha choices
14:	movl cs_aok(,%esi,4), %eax
	cmpl $-1, %eax
	je 15f
	movl vs_cw, %ebx
	orl %eax, %ebx
	call cs_ctest
	jc .Lfound
15:	incl %esi
	cmpl $6, %esi
	jb 14b
.Lcnext:
	incl %edi
	cmpl $4096, %edi
	jb .Lcol
.Lnext_asg:
	incl %ebp
	jmp .Lasg
.Lnext_imod:
	incl cs_imod
	cmpl $5, cs_imod
	jb .Limod
	jmp .Lnotfound
.Lfound:
	movl %ebx, %eax
	movl %ebp, %edx
	movl cs_imod, %ecx
	shll $10, %ecx
	orl %ecx, %edx
	popl %ebp
	popl %edi
	popl %esi
	popl %ebx
	clc
	ret
.Lnotfound:
	popl %ebp
	popl %edi
	popl %esi
	popl %ebx
	stc
	ret

# cs_mul4(eax, edx = R G B A bytes) -> eax = the products / 255
cs_mul4:
	pushl %ebx
	pushl %esi
	pushl %edi
	movl %eax, %esi
	movl %edx, %edi
	xorl %ebx, %ebx
	movl $4, %ecx
1:	rorl $8, %ebx
	movl %esi, %eax
	andl $0xFF, %eax
	movl %edi, %edx
	andl $0xFF, %edx
	imull %edx, %eax
	addl $127, %eax
	movl $0x8081, %edx		# / 255: x * 0x8081 >> 23
	imull %edx, %eax
	shrl $23, %eax
	orl %eax, %ebx
	shrl $8, %esi
	shrl $8, %edi
	decl %ecx
	jnz 1b
	rorl $8, %ebx
	movl %ebx, %eax
	popl %edi
	popl %esi
	popl %ebx
	ret

# cs_asgv(eax = 0 black 1 prim 2 env 3 white, ebx = vector) -> R G B A
cs_asgv:
	cmpl $1, %eax
	jb 1f
	je 2f
	cmpl $2, %eax
	je 3f
	movl $-1, %eax
	ret
1:	xorl %eax, %eax
	ret
2:	movl cv_pr(,%ebx,4), %eax
	ret
3:	movl cv_en(,%ebx,4), %eax
	ret

# cs_atest(ebx = word) -> CF set when its alpha matches on all vectors
cs_atest:
	pushl %ecx
	xorl %ecx, %ecx
1:	call ve_a
	movzbl cs_exp+3(,%ecx,4), %edx
	subl %edx, %eax
	addl $3, %eax
	cmpl $6, %eax
	ja 2f
	incl %ecx
	cmpl $4, %ecx
	jb 1b
	popl %ecx
	stc
	ret
2:	popl %ecx
	clc
	ret

# cs_ctest(ebx = word) -> CF set when R G B match on all vectors
cs_ctest:
	pushl %ecx
	pushl %esi
	xorl %ecx, %ecx			# vector
1:	xorl %esi, %esi			# channel
2:	call ve_c
	movzbl cs_exp(%esi,%ecx,4), %edx
	subl %edx, %eax
	addl $3, %eax
	cmpl $6, %eax
	ja 3f
	incl %esi
	cmpl $3, %esi
	jb 2b
	incl %ecx
	cmpl $4, %ecx
	jb 1b
	popl %esi
	popl %ecx
	stc
	ret
3:	popl %esi
	popl %ecx
	clc
	ret

# ve_aother / ve_alocal (ebx = word, ecx = vector) -> eax
ve_aother:
	movl %ebx, %eax
	shrl $2, %eax
	andl $3, %eax
	jz 1f
	cmpl $1, %eax
	je 2f
	movzbl cs_c1+3(,%ecx,4), %eax
	ret
1:	movzbl cs_sh+3(,%ecx,4), %eax
	ret
2:	movzbl cv_t+3(,%ecx,4), %eax
	ret
ve_alocal:
	testl $3 << 5, %ebx
	jz 1f
	movzbl cs_c0+3(,%ecx,4), %eax
	ret
1:	movzbl cs_sh+3(,%ecx,4), %eax
	ret

# ve_a(ebx = word, ecx = vector) -> eax = the Voodoo's alpha (0..255)
ve_a:
	pushl %edx
	pushl %esi
	xorl %esi, %esi			# src
	testl $1 << 17, %ebx
	jnz 1f
	call ve_aother
	movl %eax, %esi
1:	testl $1 << 18, %ebx
	jz 2f
	call ve_alocal
	subl %eax, %esi
2:	movl %ebx, %edx			# factor
	shrl $19, %edx
	andl $7, %edx
	xorl %eax, %eax
	cmpl $0, %edx
	je 3f
	cmpl $2, %edx
	je 4f
	cmpl $4, %edx
	je 5f
	call ve_alocal			# 1, 3
	jmp 3f
4:	call ve_aother
	jmp 3f
5:	movzbl cv_t+3(,%ecx,4), %eax
3:	testl $1 << 22, %ebx
	jnz 6f
	xorl $0xFF, %eax
6:	incl %eax
	imull %esi, %eax
	sarl $8, %eax
	movl %eax, %esi
	testl $3 << 23, %ebx
	jz 7f
	call ve_alocal
	addl %eax, %esi
7:	movl %esi, %eax
	call ve_clamp
	testl $1 << 25, %ebx
	jz 8f
	xorl $0xFF, %eax
8:	popl %esi
	popl %edx
	ret

ve_clamp:
	testl %eax, %eax
	jns 1f
	xorl %eax, %eax
	ret
1:	cmpl $255, %eax
	jbe 2f
	movl $255, %eax
2:	ret

# ve_c(ebx = word, ecx = vector, esi = channel) -> eax (0..255)
	.bss
ve_oth:	.space 4
ve_loc:	.space 4
	.text
ve_c:
	pushl %edx
	pushl %edi
	leal (%esi,%ecx,4), %edi	# byte index
	movl %ebx, %eax			# other
	andl $3, %eax
	jz 1f
	cmpl $1, %eax
	je 2f
	movzbl cs_c1(%edi), %eax
	jmp 3f
1:	movzbl cs_sh(%edi), %eax
	jmp 3f
2:	movzbl cv_t(%edi), %eax
3:	movl %eax, ve_oth
	testl $1 << 4, %ebx		# local
	jz 4f
	movzbl cs_c0(%edi), %eax
	jmp 5f
4:	movzbl cs_sh(%edi), %eax
5:	movl %eax, ve_loc
	xorl %edx, %edx			# src
	testl $1 << 8, %ebx
	jnz 6f
	movl ve_oth, %edx
6:	testl $1 << 9, %ebx
	jz 7f
	subl ve_loc, %edx
7:	movl %ebx, %eax			# factor
	shrl $10, %eax
	andl $7, %eax
	jz 8f
	cmpl $1, %eax
	je 9f
	cmpl $2, %eax
	je 10f
	cmpl $3, %eax
	je 11f
	cmpl $4, %eax
	je 12f
	movzbl cv_t(%edi), %eax		# 5: texture RGB
	jmp 8f
9:	movl ve_loc, %eax
	jmp 8f
10:	call ve_aother
	jmp 8f
11:	call ve_alocal
	jmp 8f
12:	movzbl cv_t+3(,%ecx,4), %eax
8:	testl $1 << 13, %ebx
	jnz 13f
	xorl $0xFF, %eax
13:	incl %eax
	imull %edx, %eax
	sarl $8, %eax
	movl %ebx, %edx			# add
	shrl $14, %edx
	andl $3, %edx
	jz 14f
	cmpl $1, %edx
	jne 15f
	addl ve_loc, %eax
	jmp 14f
15:	movl %eax, %edx
	call ve_alocal
	addl %edx, %eax
14:	call ve_clamp
	testl $1 << 16, %ebx
	jz 16f
	xorl $0xFF, %eax
16:	popl %edi
	popl %edx
	ret

# ------------------------------------------------------------------ textures

# tx_dim(esi = tile, eax = cm, edx = mask, ecx = clamp limit) -> eax =
# texture size along one axis (power of two, 2..256), edx = 1 if clamped
tx_dim:
	testl $2, %eax			# clamp (bit 1, or no mask): the range
	jnz 1f
	testl %edx, %edx
	jz 1f
	movl %eax, %ecx			# wrap: one period (mirrored: two)
	movl $1, %eax
	pushl %ecx
	movl %edx, %ecx
	cmpl $8, %ecx
	jbe 2f
	movl $8, %ecx
2:	shll %cl, %eax
	popl %ecx
	testl $1, %ecx
	jz 3f
	addl %eax, %eax
3:	xorl %edx, %edx
	jmp 4f
1:	leal 1(%ecx), %eax
	movl $1, %edx
4:	cmpl $2, %eax			# a power of two, 2..256
	jae 5f
	movl $2, %eax
5:	cmpl $256, %eax
	jbe 6f
	movl $256, %eax
6:	leal -1(%eax), %ecx
	testl %eax, %ecx
	jz 7f
	bsrl %eax, %ecx
	movl $2, %eax
	shll %cl, %eax
7:	ret

# vd_texture -- the current tile as a Voodoo texture: vs_tmode / tlod /
# tbase and the coordinate transform
	.bss
vt_tile:	.space 4
	.text
vd_texture:
	pushl %ebx
	pushl %esi
	pushl %edi
	movl pp_t0, %esi		# TEXEL0's tile (TEXEL1's when only it)
	cmpl $0, pp_tex0
	jne 1f
	cmpl $0, vs_bake
	jne 1f
	movl pp_t1, %esi
1:	movl %esi, vt_tile
	call vd_texxform
	movl vd_texgen, %eax		# nothing loaded or changed since?
	cmpl vt_lastgen, %eax
	jne 2f
	cmpl vt_lasttile, %esi
	jne 2f
	movl tx_ws, %eax
	cmpl vt_lastws, %eax
	jne 2f
	cmpl $0, vs_bake
	je 9f
	call tx_pxhash
	cmpl vt_lastpx, %eax
	je 9f
2:	movl vd_texgen, %eax
	movl %eax, vt_lastgen
	movl %esi, vt_lasttile
	movl tx_ws, %eax
	movl %eax, vt_lastws
	call tx_pxhash
	movl %eax, vt_lastpx
	# sizes
	movzbl T_CMS(%esi), %eax
	movzbl T_MASKS(%esi), %edx
	movl T_CLAMPS(%esi), %ecx
	call tx_dim
	cmpl $0, tx_win			# a window: 128 texels, clamped
	je 21f
	movl $128, %eax
	movl $1, %edx
21:	movl %eax, tx_w
	movl %edx, %ebx			# clamp bits
	shll $6, %ebx
	movzbl T_CMT(%esi), %eax
	movzbl T_MASKT(%esi), %edx
	movl T_CLAMPT(%esi), %ecx
	call tx_dim
	movl %eax, tx_h
	shll $7, %edx
	orl %edx, %ebx
	movl %ebx, tx_clamp
3:	movl tx_h, %eax			# aspect at most 8:1 (more texels)
	shll $3, %eax
	cmpl tx_w, %eax
	jae 4f
	shll $1, tx_h
	jmp 3b
4:	movl tx_w, %eax
	shll $3, %eax
	cmpl tx_h, %eax
	jae 5f
	shll $1, tx_w
	jmp 4b
5:	call tx_key			# tx_hash, tx_chk
	movl tx_hash, %ebx
	andl $NTEX - 1, %ebx
	shll $5, %ebx
	movl tc_epoch, %eax
	cmpl tc_ent+20(%ebx), %eax
	jne 6f
	movl tx_hash, %eax
	cmpl tc_ent(%ebx), %eax
	jne 6f
	movl tx_chk, %eax
	cmpl tc_ent+4(%ebx), %eax
	jne 6f
	jmp 7f
6:	call tx_make			# -> tc_ent[ebx]
7:	movl tc_ent+12(%ebx), %eax	# texture registers
	movl vs_copy, %ecx		# filter: bilinear unless point / copy
	orl %ecx, %ecx
	jnz 8f
	cmpl $0, pp_filt
	je 8f
	orl $TM_BILERP, %eax
8:	movl %eax, vs_tmode
	movl tc_ent+16(%ebx), %eax
	movl %eax, vs_tlod
	movl tc_ent+8(%ebx), %eax
	movl %eax, vs_tbase
	movl tc_ent+24(%ebx), %eax	# 2^lod
	movl %eax, vs_mul
9:	popl %edi
	popl %esi
	popl %ebx
	ret

# vd_texxform -- s' = s * 2^-shift - uls / 4 (+ .5 for bilinear), per
# tile (esi); copy mode: no shift, whole texels
vd_texxform:
	cmpl $0, vs_copy
	je 1f
	fld1
	fsts vs_ks
	fstps vs_kt
	movl T_ULS(%esi), %eax
	shrl $2, %eax
	addl tx_ws, %eax
	movl %eax, vt_f
	fildl vt_f
	fstps vs_offs
	movl T_ULT(%esi), %eax
	shrl $2, %eax
	movl %eax, vt_f
	fildl vt_f
	fstps vs_offt
	movl $0, vs_half
	ret
1:	movzbl T_SHIFTS(%esi), %eax
	call tx_shiftk
	fstps vs_ks
	movzbl T_SHIFTT(%esi), %eax
	call tx_shiftk
	fstps vs_kt
	fildl T_ULS(%esi)
	fdivs f_4
	fiaddl tx_ws
	fstps vs_offs
	fildl T_ULT(%esi)
	fdivs f_4
	fstps vs_offt
	movl $0, vs_half
	cmpl $0, pp_filt
	je 2f
	movl f_half2, %eax
	movl %eax, vs_half
2:	ret

# tx_shiftk(eax = shift) -> st0 = 2^-shift (1..10), 2^(16-shift) (11..15)
tx_shiftk:
	movl $1, %edx
	cmpl $10, %eax
	ja 1f
	movl %eax, %ecx
	shll %cl, %edx
	movl %edx, vt_f
	fld1
	fidivl vt_f
	ret
1:	movl $16, %ecx
	subl %eax, %ecx
	shll %cl, %edx
	movl %edx, vt_f
	fildl vt_f
	ret

# tx_pxhash -> eax = a hash of the constant colours a baked texture uses
tx_pxhash:
	xorl %eax, %eax
	cmpl $0, vs_bake
	je 1f
	movl px+S_PRIM*4, %eax
	roll $5, %eax
	xorl px+S_ENV*4, %eax
	roll $5, %eax
	xorl px+S_PLODF*4, %eax
	roll $5, %eax
	xorl px+S_K4*4, %eax
	roll $5, %eax
	xorl px+S_K5*4, %eax
	roll $5, %eax
	xorl cc_w0, %eax
	roll $5, %eax
	xorl cc_w1, %eax
	roll $5, %eax
	xorl px+S_KEYC*4, %eax
1:	ret

	.macro HMIX reg
	xorl \reg, tx_hash
	movl tx_hash, %eax
	imull $0x01000193, %eax		# FNV-style
	roll $7, %eax
	movl %eax, tx_hash
	addl \reg, tx_chk
	roll $3, tx_chk
	.endm

# tx_key -- tx_hash / tx_chk over the tile, sizes, TLUT mode, the TMEM
# bytes it reads and (baked) the combine state
tx_key:
	pushl %ebx
	pushl %esi
	pushl %edi
	movl vt_tile, %esi
	movl $0x811C9DC5, tx_hash
	movl $0, tx_chk
	xorl %ebx, %ebx			# the descriptor but its position:
1:	movl (%esi,%ebx,4), %edx	# dwords 0..4 (format .. palette), 9, 10
	HMIX %edx			# (clamp limits)
	incl %ebx
	cmpl $5, %ebx
	jb 1b
	movl T_CLAMPS(%esi), %edx
	HMIX %edx
	movl T_CLAMPT(%esi), %edx
	HMIX %edx
	movl tx_ws, %edx
	HMIX %edx
	movl tx_win, %edx
	HMIX %edx
	movl tx_w, %edx
	shll $16, %edx
	orl tx_h, %edx
	HMIX %edx
	movl pp_tlut, %edx
	HMIX %edx
	movl vs_bake, %edx
	HMIX %edx
	call tx_pxhash
	movl %eax, %edx
	HMIX %edx
	movl T_TMEM(%esi), %edi		# TMEM: line * the rows texel() reads
	andl $0xFFC, %edi		# (clamped: up to the limit; wrapped:
	movl T_CLAMPT(%esi), %ecx	# a period), or all of it
	incl %ecx
	testb $2, T_CMT(%esi)
	jnz 21f
	movzbl T_MASKT(%esi), %edx
	testl %edx, %edx
	jz 21f
	movl %edx, %ecx
	movl $1, %edx
	shll %cl, %edx
	movl %edx, %ecx
21:	cmpl tx_h, %ecx
	jbe 22f
	movl tx_h, %ecx
22:	imull T_LINE(%esi), %ecx
	cmpb $2, T_FMT(%esi)		# CI: the palette; 32 bpp: both halves
	je 2f
	cmpb $3, T_SIZE(%esi)
	je 2f
	cmpl $4096, %ecx
	ja 2f
	testl %ecx, %ecx
	jnz 3f
2:	xorl %edi, %edi
	movl $4096, %ecx
3:	shrl $2, %ecx
	incl %ecx
4:	movl tmem(%edi), %edx
	HMIX %edx
	addl $4, %edi
	andl $0xFFC, %edi
	decl %ecx
	jnz 4b
	popl %edi
	popl %esi
	popl %ebx
	ret

# tx_make(ebx = cache entry offset) -- texels into tx_buf, a format,
# texture memory, the download, the entry
	.bss
tm_lod:		.space 4
tm_aspect:	.space 4
tm_wider:	.space 4
tm_bytes:	.space 4
tm_base:	.space 4
tm_t:		.space 4
	.text
tx_make:
	pushl %ebx
	pushl %esi
	pushl %edi
	pushl %ebp
	incl vd_stats+16
	movl vt_tile, %esi
	.ifdef DEBUG
	cmpl $1, vd_dbg
	jne 91f
	DMSG "texmake "
	DHEX tx_hash
	DMSG " "
	DHEX tx_chk
	DMSG " ent "
	DHEX %ebx
	DMSG " tile "
	DHEX (%esi)
	DHEX T_TMEM(%esi)
	DHEX T_LINE(%esi)
	DMSG " ws "
	DHEX tx_ws
	DNL
91:
	.endif
	movl $1, tx_gray
	movl $1, tx_a1
	movl $tx_buf, %edi
	movl $0, tm_t
1:	movl tm_t, %eax
	cmpl tx_h, %eax
	jae 5f
	xorl %ebp, %ebp			# s
2:	cmpl tx_w, %ebp
	jae 4f
	movl %ebp, %eax
	addl tx_ws, %eax
	movl tm_t, %edx
	movl %esi, %ecx
	call texel			# R G B A bytes
	cmpl $0, vs_bake
	je 3f
	movl %eax, px+S_T0*4		# baked: the first cycle on it
	movl %eax, px+S_T1*4
	shrl $24, %eax
	imull $0x01010101, %eax
	movl %eax, px+S_T0A*4
	movl %eax, px+S_T1A*4
	pushl %esi
	movl $pp_cc, %esi
	call cc_eval
	cmpl $3, vs_bake		# both cycles
	jne 34f
	movl $pp_cc+32, %esi
	call cc_eval
34:	popl %esi
	movl px+S_COMB*4, %eax
3:	movl %eax, (%edi)
	movl %eax, %edx			# grey? alpha 0 / 255 only?
	movl %eax, %ecx
	shrl $8, %edx
	xorl %eax, %edx
	testl $0xFF, %edx		# g = r
	jnz 31f
	shrl $16, %ecx
	xorb %al, %cl
	jz 32f				# b = r
31:	movl $0, tx_gray
32:	movl %eax, %ecx
	shrl $24, %ecx
	jz 33f
	cmpl $255, %ecx
	je 33f
	movl $0, tx_a1
33:	addl $4, %edi
	incl %ebp
	jmp 2b
4:	incl tm_t
	jmp 1b
5:	# format: AI88 for grey, ARGB1555 for 0/255 alpha, else ARGB4444
	movl $TF_ARGB4444, %eax
	cmpl $0, tx_a1
	je 6f
	movl $TF_ARGB1555, %eax
6:	cmpl $0, tx_gray
	je 7f
	movl $TF_AI88, %eax
7:	movl %eax, tx_fmt
	# lod: the larger side is 256 >> lod; aspect = log2(larger / smaller)
	movl tx_w, %eax
	movl tx_h, %edx
	xorl %ecx, %ecx			# s wider
	cmpl %edx, %eax
	jb 8f
	incl %ecx
	xchgl %eax, %edx		# eax = smaller, edx = larger
8:	movl %ecx, tm_wider
	bsrl %edx, %ecx
	bsrl %eax, %eax
	negl %eax
	addl %ecx, %eax
	movl %eax, tm_aspect
	movl $8, %eax
	subl %ecx, %eax
	movl %eax, tm_lod
	# memory: w * h * 2 bytes from the ring, 8-byte aligned
	movl tx_w, %eax
	imull tx_h, %eax
	addl %eax, %eax
	addl $7, %eax
	andl $~7, %eax
	movl %eax, tm_bytes
	movl tc_next, %ecx
	addl %eax, %ecx
	cmpl $TEX_HI, %ecx
	jbe 9f
	movl $TEX_LO, tc_next		# full: around again
	movl tc_next, %ecx
	addl %eax, %ecx
9:	movl tc_next, %eax
	movl %eax, tm_base
	movl %ecx, tc_next
	call tx_evict			# entries in [base, base + bytes) go
	# the entry: hash, check, base register, textureMode, tLOD, epoch, mul
	popl %ebp
	popl %edi
	popl %esi
	popl %ebx
	pushl %ebx
	pushl %esi
	pushl %edi
	pushl %ebp
	movl tx_hash, %eax
	movl %eax, tc_ent(%ebx)
	movl tx_chk, %eax
	movl %eax, tc_ent+4(%ebx)
	movl tc_epoch, %eax
	movl %eax, tc_ent+20(%ebx)
	movl tm_bytes, %eax		# where it lives (tx_evict)
	shrl $3, %eax
	shll $18, %eax
	movl tm_base, %ecx
	shrl $3, %ecx
	orl %ecx, %eax
	movl %eax, tc_ent+28(%ebx)
	call tx_lodoff			# base register = (base - lod offset) / 8
	movl tm_base, %ecx
	subl %eax, %ecx
	shrl $3, %ecx
	movl %ecx, tc_ent+8(%ebx)
	movl tx_fmt, %eax		# textureMode (filter added per use)
	shll $8, %eax
	orl $TM_PERSP | TM_LOCAL, %eax
	orl tx_clamp, %eax
	movl %eax, tc_ent+12(%ebx)
	movl tm_lod, %eax		# tLOD: lodmin = lodmax = lod (4.2)
	shll $2, %eax
	movl %eax, %ecx
	shll $6, %ecx
	orl %ecx, %eax
	movl tm_aspect, %ecx
	shll $21, %ecx
	orl %ecx, %eax
	cmpl $0, tm_wider
	je 10f
	orl $1 << 20, %eax
10:	movl %eax, tc_ent+16(%ebx)
	movl $1, %eax			# mul = 2^lod (float)
	movl tm_lod, %ecx
	shll %cl, %eax
	movl %eax, vt_f
	fildl vt_f
	fstps tc_ent+24(%ebx)
	call tx_upload
	popl %ebp
	popl %edi
	popl %esi
	popl %ebx
	ret

# tx_evict -- forget cached textures that overlap [tm_base, + tm_bytes)
tx_evict:
	pushl %ebx
	pushl %esi
	movl tm_base, %ecx
	movl %ecx, %edx
	addl tm_bytes, %edx
	xorl %ebx, %ebx
1:	cmpl $0, tc_ent+20(%ebx)
	je 2f
	movl tc_ent+28(%ebx), %eax	# start / 8 | bytes / 8 << 18
	movl %eax, %esi
	andl $0x3FFFF, %eax
	shll $3, %eax
	shrl $18, %esi
	shll $3, %esi
	addl %eax, %esi
	cmpl %edx, %eax
	jae 2f
	cmpl %ecx, %esi
	jbe 2f
	movl $0, tc_ent+20(%ebx)
2:	addl $32, %ebx
	cmpl $NTEX * 32, %ebx
	jb 1b
	popl %esi
	popl %ebx
	ret

# tx_lodoff -> eax = bytes of the levels above tm_lod (16-bit texels)
tx_lodoff:
	pushl %ebx
	movl $256, %ecx			# level 0 size: larger x smaller
	movl $256, %edx
	pushl %ecx
	movl tm_aspect, %ecx
	shrl %cl, %edx
	popl %ecx
	xorl %eax, %eax
	xorl %ebx, %ebx
1:	cmpl tm_lod, %ebx
	jae 2f
	pushl %ecx
	imull %edx, %ecx
	addl %ecx, %eax
	addl %ecx, %eax
	popl %ecx
	shrl $1, %ecx
	jnz 3f
	incl %ecx
3:	shrl $1, %edx
	jnz 4f
	incl %edx
4:	incl %ebx
	jmp 1b
2:	popl %ebx
	ret

# tx_upload(ebx = entry) -- texture registers, then tx_buf as 16-bit
# texels through the texture window (two per write)
tx_upload:
	pushl %ebp
	movl vd_regs, %ebp
	movl $3, %eax
	call vd_wait
	movl tc_ent+12(%ebx), %eax
	movl %eax, SST_textureMode(%ebp)
	movl %eax, vh_tmode
	movl tc_ent+16(%ebx), %eax
	movl %eax, SST_tLOD(%ebp)
	movl %eax, vh_tlod
	movl tc_ent+8(%ebx), %eax
	movl %eax, SST_texBaseAddr(%ebp)
	movl %eax, vh_tbase
	movl tm_lod, %edi		# window: + lod << 17 + t << 9 + s << 1
	shll $17, %edi
	addl $SST_TEX, %edi
	addl %ebp, %edi
	movl $tx_buf, %esi
	movl $0, tm_t
1:	movl tm_t, %eax
	cmpl tx_h, %eax
	jae 9f
	movl $32, %eax			# a row: up to 128 writes, 32 at a time
	call vd_wait
	xorl %ecx, %ecx			# s
2:	movl 4(%esi), %eax
	call tx_px16
	shll $16, %eax
	pushl %eax
	movl (%esi), %eax
	call tx_px16
	popl %edx
	orl %edx, %eax
	movl %eax, (%edi,%ecx,2)
	addl $8, %esi
	addl $2, %ecx
	testl $63, %ecx
	jnz 3f
	pushl %ecx
	movl $32, %eax
	call vd_wait
	popl %ecx
3:	cmpl tx_w, %ecx
	jb 2b
	addl $512, %edi
	incl tm_t
	jmp 1b
9:	popl %ebp
	ret

# tx_px16(eax = R G B A bytes) -> eax = the texel in tx_fmt
tx_px16:
	cmpl $TF_AI88, tx_fmt
	jne 1f
	movl %eax, %edx			# A << 8 | I (= R)
	shrl $16, %edx
	andl $0xFF00, %edx
	andl $0xFF, %eax
	orl %edx, %eax
	ret
1:	pushl %ebx
	pushl %ecx
	cmpl $TF_ARGB1555, tx_fmt
	jne 2f
	movl %eax, %ebx			# a1 r5 g5 b5
	shrl $31, %ebx
	shll $15, %ebx
	movl %eax, %ecx
	andl $0xF8, %ecx
	shll $7, %ecx
	orl %ecx, %ebx
	movl %eax, %ecx
	shrl $6, %ecx
	andl $0x3E0, %ecx
	orl %ecx, %ebx
	shrl $19, %eax
	andl $0x1F, %eax
	orl %ebx, %eax
	popl %ecx
	popl %ebx
	ret
2:	movl %eax, %ebx			# a4 r4 g4 b4
	shrl $16, %ebx
	andl $0xF000, %ebx
	movl %eax, %ecx
	andl $0xF0, %ecx
	shll $4, %ecx
	orl %ecx, %ebx
	movl %eax, %ecx
	shrl $8, %ecx
	andl $0xF0, %ecx
	orl %ecx, %ebx
	shrl $20, %eax
	andl $0x0F, %eax
	orl %ebx, %eax
	popl %ecx
	popl %ebx
	ret
