# optn64 core: F3DEX2 graphics microcode, high-level.
#
# Walks the task's display list, transforms and lights vertices on the
# x87, clips triangles against the near plane (Sutherland-Hodgman) and
# hands screen-space triangles to raster.s.  RDP commands embedded in the
# list go to rdp.s.  Command layout follows the F3DEX2 GBI (gbi.h).

	.include "defs.inc"
	.include "rdp.inc"

	.set RDRAM_MASK,	0x007FFFFF
	.set NVTX,		64
	.set VTX_SZ,		96
	.set V_CLIP,		0		# x y z w (clip space)
	.set V_RV,		16		# raster vertex (RV_* layout, 48 bytes)
	.set V_FLAGS,		64		# 1: behind the near plane
	.set V_S,		68		# texels, before perspective
	.set V_T,		72

	.set G_ZBUFFER,		0x00000001
	.set G_SHADE,		0x00000004
	.set G_CULL_FRONT,	0x00000200
	.set G_CULL_BACK,	0x00000400
	.set G_FOG,		0x00010000
	.set G_LIGHTING,	0x00020000
	.set G_TEXTURE_GEN,	0x00040000
	.set G_SHADING_SMOOTH,	0x00200000

	.bss
	.balign 16
seg:		.space 16*4
dl_stack:	.space 32*4
dl_sp:		.space 4
dl_pc:		.space 4
mv_stack:	.space 32*64		# float 4x4, row vectors
mv_sp:		.space 4		# index of the current modelview
proj:		.space 64
mvp:		.space 64
mtx_tmp:	.space 64
mtx_tmp2:	.space 64
mvp_dirty:	.space 4
vp_scale:	.space 12		# viewport, pixels
vp_trans:	.space 12
geom:		.space 4
tex_ss:		.space 4		# float: texels per vertex s unit
tex_st:		.space 4
tex_tile:	.space 4
nlights:	.space 4
lights:		.space 10*32		# r g b (floats), dx dy dz (unit floats)
fog_mul:	.space 4
fog_off:	.space 4
vtx:		.space NVTX*VTX_SZ
clipv:		.space 8*VTX_SZ		# vertices made by clipping
poly_a:		.space 8*4		# vertex pointer lists for clipping
poly_b:		.space 8*4
poly_n:		.space 4
nclip:		.space 4
fscratch:	.space 16
	.ifdef DEBUG
gfx_unk:	.space 256		# unknown opcodes already reported
	.endif

	.section .rodata
	.balign 4
f_1:		.float 1.0
f_0:		.float 0.0
f_255:		.float 255.0
f_quarter:	.float 0.25
f_65536i:	.float 0.0000152587890625	# 1/65536
f_32k:		.float 32767.5
f_eps:		.float 0.00001
f_inv127:	.float 0.0078740157480315
f_inv2m:	.float 0.0000004768371582	# 1/2097152 = 1/65536/32
	.text

# ------------------------------------------------------------------ helpers

# segaddr(eax=segmented) -> eax = physical
segaddr:
	movl %eax, %edx
	shrl $24, %edx
	andl $15, %edx
	andl $0x00FFFFFF, %eax
	addl seg(,%edx,4), %eax
	andl $RDRAM_MASK, %eax
	ret

	.macro RD32 addr, dst		# guest word at physical addr
	movl \addr, \dst
	andl $RDRAM_MASK & ~3, \dst
	movl rdram(\dst), \dst
	.endm

# rd16s(eax=addr) -> eax sign-extended halfword
rd16s:
	xorl $2, %eax
	andl $RDRAM_MASK, %eax
	movswl rdram(%eax), %eax
	ret
rd16u:
	xorl $2, %eax
	andl $RDRAM_MASK, %eax
	movzwl rdram(%eax), %eax
	ret
rd8u:
	xorl $3, %eax
	andl $RDRAM_MASK, %eax
	movzbl rdram(%eax), %eax
	ret
rd8s:
	xorl $3, %eax
	andl $RDRAM_MASK, %eax
	movsbl rdram(%eax), %eax
	ret

# load_mtx(eax=phys addr, edx=float[16] out) -- s15.16 fixed point
load_mtx:
	pushl %ebx
	pushl %esi
	pushl %edi
	movl %eax, %esi
	movl %edx, %edi
	xorl %ebx, %ebx
1:	leal (%esi,%ebx,2), %eax
	call rd16s			# integer part
	shll $16, %eax
	pushl %eax
	leal 32(%esi,%ebx,2), %eax
	call rd16u			# fraction
	orl (%esp), %eax
	movl %eax, (%esp)
	fildl (%esp)
	fmuls f_65536i
	fstps (%edi,%ebx,4)
	addl $4, %esp
	incl %ebx
	cmpl $16, %ebx
	jb 1b
	popl %edi
	popl %esi
	popl %ebx
	ret

# mtx_mul(eax=A, edx=B, ecx=out) -- out = A * B (out may alias neither)
mtx_mul:
	pushl %ebx
	pushl %esi
	pushl %edi
	movl %eax, %esi
	movl %edx, %edi
	xorl %ebx, %ebx			# i*16
1:	pushl %ecx
	xorl %ecx, %ecx			# j*4
2:	flds (%esi,%ebx)		# A[i][0] * B[0][j] + ...
	fmuls (%edi,%ecx)
	flds 4(%esi,%ebx)
	fmuls 16(%edi,%ecx)
	faddp
	flds 8(%esi,%ebx)
	fmuls 32(%edi,%ecx)
	faddp
	flds 12(%esi,%ebx)
	fmuls 48(%edi,%ecx)
	faddp
	movl (%esp), %eax
	addl %ebx, %eax
	fstps (%eax,%ecx)
	addl $4, %ecx
	cmpl $16, %ecx
	jb 2b
	popl %ecx
	addl $16, %ebx
	cmpl $64, %ebx
	jb 1b
	popl %edi
	popl %esi
	popl %ebx
	ret

# mv_cur() -> eax = &current modelview
mv_cur:
	movl mv_sp, %eax
	shll $6, %eax
	addl $mv_stack, %eax
	ret

update_mvp:
	cmpl $0, mvp_dirty
	je 1f
	movl $0, mvp_dirty
	call mv_cur
	movl $proj, %edx
	movl $mvp, %ecx
	call mtx_mul
1:	ret

# ------------------------------------------------------------------ task

	.globl gfx_task
gfx_task:
	pushl %ebx
	pushl %esi
	pushl %edi
	pushl %ebp
	.ifdef DEBUG
	cmpl $0, gfx_capture		# --gfx-at: RDRAM + SP memory as the task sees them
	je 1f
	movl $'C', %eax
	subl gfx_capture, %eax		# 'A' for the first task, 'B' for the second
	movb %al, n_gfxr+3
	movb %al, n_gfxs+3
	movl $n_gfxr, %eax
	movl $rdram, %edx
	movl $0x00800000, %ecx
	call dbg_blob
	movl $n_gfxs, %eax
	movl $spmem, %edx
	movl $0x2000, %ecx
	call dbg_blob
	decl gfx_capture
1:
	.endif
	call ras_frame			# (frame skipping)
	call gfx_ucode_kind		# which graphics microcode?
	movl $f3d_tab, gfx_tab
	cmpl $UC_S2DEX, %eax
	jne 2f
	movl $s2d_tab, gfx_tab
2:	movl $0, dl_sp
	movl $0, mv_sp
	movl $1, mvp_dirty
	movl spmem+0xFF0, %eax		# data_ptr: the display list
	andl $RDRAM_MASK, %eax
	movl %eax, dl_pc
.Lcmd:
	.ifdef DOS
	call snd_tick			# the sound card's ring (core/dos/snd.s)
	.endif
	movl dl_pc, %esi
	RD32 %esi, %eax			# w0
	leal 4(%esi), %edx
	RD32 %edx, %edx			# w1
	addl $8, dl_pc
	.ifdef DEBUG
	cmpl $0, gfx_trace
	je 1f
	DMSG "dl "
	DHEX %esi
	DMSG " "
	DHEX %eax
	DMSG " "
	DHEX %edx
	DNL
1:
	.endif
	movl %eax, %ecx
	shrl $24, %ecx
	movl gfx_tab, %ebx
	call *(%ebx,%ecx,4)
	cmpl $0, dl_pc			# 0: list ended
	jne .Lcmd
	.ifdef DEBUG
	cmpl $0, gfx_trace
	je 1f
	decl gfx_trace
	DMSG "dl end of task\n"
1:
	.endif
	fldcw fpu_cw			# leave the guest's rounding mode
.Lgfx_out:
	popl %ebp
	popl %edi
	popl %esi
	popl %ebx
	ret

	.section .rodata
	.balign 4
f3d_tab:
	.long g_noop, g_vtx, g_modifyvtx, g_noop, g_branchz, g_tri1, g_tri2, g_tri2	# 00-07
	.rept 0xD3-0x08
	.long g_unknown
	.endr
	.long g_noop, g_noop, g_noop, g_noop, g_texture, g_popmtx, g_geometry, g_mtx # D3-DA
	.long g_moveword, g_movemem, g_ucode, g_dl, g_enddl, g_noop, g_half1	# DB-E1
	.long g_othermode_l, g_othermode_h, g_texrect, g_texrect		# E2-E5
	.long g_rdp, g_rdp, g_rdp, g_rdp, g_rdp, g_rdp, g_rdp, g_rdp		# E6-ED
	.long g_rdp, g_rdp, g_rdp, g_half2, g_rdp, g_rdp, g_rdp, g_rdp		# EE-F5
	.long g_rdp, g_rdp, g_rdp, g_rdp, g_rdp, g_rdp, g_rdp, g_rdpimg	# F6-FD
	.long g_rdpimg, g_rdpimg						# FE-FF

# S2DEX2 (sprite/background microcode): its own 00-0B and DA/DC, the rest
# (lists, RDP commands, othermode, moveword) as F3DEX2.  Only the
# background draws are implemented so far.
s2d_tab:
	.long g_noop, g_unknown, g_unknown, g_noop, g_unknown, g_unknown, g_unknown, g_unknown # 00-07
	.long g_unknown, g_bg, g_bg, g_noop						# 08-0B
	.rept 0xD3-0x0C
	.long g_unknown
	.endr
	.long g_noop, g_noop, g_noop, g_noop, g_noop, g_noop, g_noop, g_unknown	# D3-DA
	.long g_moveword, g_unknown, g_ucode, g_dl, g_enddl, g_noop, g_half1	# DB-E1
	.long g_othermode_l, g_othermode_h, g_texrect, g_texrect		# E2-E5
	.long g_rdp, g_rdp, g_rdp, g_rdp, g_rdp, g_rdp, g_rdp, g_rdp		# E6-ED
	.long g_rdp, g_rdp, g_rdp, g_half2, g_rdp, g_rdp, g_rdp, g_rdp		# EE-F5
	.long g_rdp, g_rdp, g_rdp, g_rdp, g_rdp, g_rdp, g_rdp, g_rdpimg	# F6-FD
	.long g_rdpimg, g_rdpimg						# FE-FF
	.text

# LOAD_UCODE: RDPHALF_1 holds the new ucode_data; w0 low 16 its size - 1
g_ucode:
	pushl %ebx
	andl $0xFFFF, %eax
	leal 1(%eax), %ebx
	movl rdp_half1, %eax
	call segaddr
	call uc_scan
	movl $f3d_tab, gfx_tab
	cmpl $UC_S2DEX, %eax
	jne 1f
	movl $s2d_tab, gfx_tab
1:	movl $1, mvp_dirty
	popl %ebx
	ret

g_noop:
	ret

g_unknown:
	.ifdef DEBUG
	cmpb $0, gfx_unk(%ecx)
	jne 1f
	movb $1, gfx_unk(%ecx)
	DMSG "gfx: unknown command "
	DHEX %eax
	DNL
1:
	.endif
	ret

# RDP commands pass through; image commands need segment translation
g_rdp:
	jmp rdp_cmd
g_rdpimg:
	pushl %eax
	movl %edx, %eax
	call segaddr
	movl %eax, %edx
	popl %eax
	jmp rdp_cmd

g_half1:
	movl %edx, rdp_half1
	ret
g_half2:
	movl %edx, rdp_half2
	ret

# texture rectangle: the next two commands carry its RDPHALF words
g_texrect:
	pushl %eax
	pushl %edx
	movl dl_pc, %ecx
	leal 4(%ecx), %eax
	RD32 %eax, %eax
	movl %eax, rdp_half1
	leal 12(%ecx), %eax
	RD32 %eax, %eax
	movl %eax, rdp_half2
	addl $16, dl_pc
	popl %edx
	popl %eax
	jmp rdp_cmd

g_dl:
	pushl %eax
	movl %edx, %eax
	call segaddr
	popl %edx
	testl $0x00FF0000, %edx		# G_DL_NOPUSH: branch
	jnz 1f
	movl dl_sp, %ecx
	cmpl $32, %ecx
	jae 2f
	movl dl_pc, %edx
	movl %edx, dl_stack(,%ecx,4)
	incl dl_sp
1:	movl %eax, dl_pc
2:	ret

g_enddl:
	movl dl_sp, %ecx
	testl %ecx, %ecx
	jz 1f
	decl %ecx
	movl %ecx, dl_sp
	movl dl_stack(,%ecx,4), %eax
	movl %eax, dl_pc
	ret
1:	movl $0, dl_pc
	ret

# BRANCH_Z: LOD switch on depth; we always take the detailed branch
g_branchz:
	movl rdp_half1, %eax
	call segaddr
	movl %eax, dl_pc
	ret

g_geometry:
	orl $0xFF000000, %eax
	andl %eax, geom
	orl %edx, geom
	ret

# SETOTHERMODE_L/H: shift = 32 - ((w0>>8)&0xFF) - len, len = (w0&0xFF)+1
	.macro OTHERMODE var
	pushl %ebx
	movl %eax, %ecx
	andl $0xFF, %ecx
	incl %ecx			# len
	movl $1, %ebx
	shll %cl, %ebx
	cmpl $32, %ecx
	jb 1f
	xorl %ebx, %ebx
1:	decl %ebx			# (1 << len) - 1
	shrl $8, %eax
	andl $0xFF, %eax
	negl %eax
	addl $32, %eax
	subl %ecx, %eax			# shift
	movl %eax, %ecx
	shll %cl, %ebx			# mask
	andl %ebx, %edx
	notl %ebx
	andl %ebx, \var
	orl %edx, \var
	popl %ebx
	jmp dirty
	.endm
g_othermode_l:
	OTHERMODE om_l
g_othermode_h:
	OTHERMODE om_h

# TEXTURE: w1 = scaleS << 16 | scaleT, w0: tile bits 10:8
g_texture:
	movl %eax, %ecx
	shrl $8, %ecx
	andl $7, %ecx
	movl %ecx, tex_tile
	movl %ecx, pp_tile
	movl $1, pp_dirty
	movl %edx, %eax
	shrl $16, %eax
	movl %eax, fscratch
	fildl fscratch
	fmuls f_inv2m			# scale / 65536 / 32 (s10.5 -> texels)
	fstps tex_ss
	andl $0xFFFF, %edx
	movl %edx, fscratch
	fildl fscratch
	fmuls f_inv2m
	fstps tex_st
	ret

# copy64(eax=src, edx=dst) -- one 4x4 float matrix
copy64:
	pushl %esi
	pushl %edi
	movl %eax, %esi
	movl %edx, %edi
	movl $16, %ecx
	rep movsl
	popl %edi
	popl %esi
	ret

# MTX: params = (w0 & 0xFF) ^ PUSH; bit0 push, bit1 load, bit2 projection
g_mtx:
	pushl %ebx
	movl %eax, %ebx
	andl $0xFF, %ebx
	xorl $1, %ebx
	movl %edx, %eax
	call segaddr
	movl $mtx_tmp, %edx
	call load_mtx
	movl $1, mvp_dirty
	testl $4, %ebx
	jz .Lmv
	testl $2, %ebx			# projection: load, or P = M * P
	jz 1f
	movl $mtx_tmp, %eax
	movl $proj, %edx
	call copy64
	popl %ebx
	ret
1:	movl $mtx_tmp, %eax
	movl $proj, %edx
	movl $mtx_tmp2, %ecx
	call mtx_mul
	movl $mtx_tmp2, %eax
	movl $proj, %edx
	call copy64
	popl %ebx
	ret
.Lmv:	testl $1, %ebx			# push: duplicate the current one
	jz 2f
	cmpl $31, mv_sp
	jae 2f
	call mv_cur
	leal 64(%eax), %edx
	call copy64
	incl mv_sp
2:	call mv_cur
	testl $2, %ebx
	jz 3f
	movl %eax, %edx			# load
	movl $mtx_tmp, %eax
	call copy64
	popl %ebx
	ret
3:	movl %eax, %edx			# MV = M * MV
	pushl %edx
	movl $mtx_tmp, %eax
	movl $mtx_tmp2, %ecx
	call mtx_mul
	popl %edx
	movl $mtx_tmp2, %eax
	call copy64
	popl %ebx
	ret

g_popmtx:
	shrl $6, %edx			# bytes / 64
	movl mv_sp, %eax
	subl %edx, %eax
	jns 1f
	xorl %eax, %eax
1:	movl %eax, mv_sp
	movl $1, mvp_dirty
	ret

# MOVEWORD: index = (w0>>16)&0xFF, offset = w0&0xFFFF
g_moveword:
	movl %eax, %ecx
	shrl $16, %ecx
	andl $0xFF, %ecx
	andl $0xFFFF, %eax
	cmpl $0x06, %ecx		# G_MW_SEGMENT
	jne 1f
	shrl $2, %eax
	andl $15, %eax
	andl $0x00FFFFFF, %edx
	movl %edx, seg(,%eax,4)
	ret
1:	cmpl $0x02, %ecx		# G_MW_NUMLIGHT: w1 = n * 24
	jne 2f
	movl %edx, %eax
	xorl %edx, %edx
	movl $24, %ecx
	divl %ecx
	cmpl $7, %eax
	jbe 3f
	movl $7, %eax
3:	movl %eax, nlights
	ret
2:	cmpl $0x08, %ecx		# G_MW_FOG: multiplier << 16 | offset
	jne 4f
	movl %edx, %eax
	sarl $16, %eax
	movl %eax, fog_mul
	movswl %dx, %edx
	movl %edx, fog_off
4:	ret

# MOVEMEM: idx = w0&0xFF, offset = ((w0>>8)&0xFF)*8
g_movemem:
	pushl %ebx
	movl %eax, %ebx
	movl %edx, %eax
	call segaddr
	movl %ebx, %ecx
	andl $0xFF, %ecx
	cmpl $8, %ecx			# G_MV_VIEWPORT
	je .Lviewport
	cmpl $10, %ecx			# G_MV_LIGHT
	je .Llight
	popl %ebx
	ret
.Lviewport:
	movl %eax, %ebx
	xorl %ecx, %ecx
1:	leal (%ebx,%ecx,2), %eax
	pushl %ecx
	call rd16s
	movl %eax, fscratch
	fildl fscratch
	fmuls f_quarter
	popl %ecx
	fstps vp_scale(,%ecx,4)
	leal 8(%ebx,%ecx,2), %eax
	pushl %ecx
	call rd16s
	movl %eax, fscratch
	fildl fscratch
	fmuls f_quarter
	popl %ecx
	fstps vp_trans(,%ecx,4)
	incl %ecx
	cmpl $3, %ecx
	jb 1b
	popl %ebx
	ret
.Llight:				# light n at offset (n+2)*24
	shrl $8, %ebx
	andl $0xFF, %ebx
	shll $3, %ebx
	pushl %eax
	movl %ebx, %eax
	xorl %edx, %edx
	movl $24, %ecx
	divl %ecx
	subl $2, %eax
	jb 9f
	cmpl $9, %eax
	ja 9f
	shll $5, %eax
	leal lights(%eax), %ebx		# ebx = light record
	popl %edx			# light source address
	pushl %esi
	movl %edx, %esi
	xorl %ecx, %ecx
2:	leal (%esi,%ecx), %eax		# colour bytes 0..2
	pushl %ecx
	call rd8u
	popl %ecx
	movl %eax, fscratch
	fildl fscratch
	fstps (%ebx,%ecx,4)
	leal 8(%esi,%ecx), %eax		# direction bytes 8..10
	pushl %ecx
	call rd8s
	popl %ecx
	movl %eax, fscratch
	fildl fscratch
	fstps 12(%ebx,%ecx,4)
	incl %ecx
	cmpl $3, %ecx
	jb 2b
	# normalise the direction
	flds 12(%ebx)
	fmul %st(0), %st
	flds 16(%ebx)
	fmul %st(0), %st
	faddp
	flds 20(%ebx)
	fmul %st(0), %st
	faddp
	fsqrt
	fld %st(0)
	fcomps f_eps
	fnstsw %ax
	sahf
	jae 3f
	fstp %st(0)
	fld1
3:	fdivrs f_1			# 1/len
	xorl %ecx, %ecx
4:	flds 12(%ebx,%ecx,4)
	fmul %st(1), %st
	fstps 12(%ebx,%ecx,4)
	incl %ecx
	cmpl $3, %ecx
	jb 4b
	fstp %st(0)
	popl %esi
	popl %ebx
	ret
9:	popl %eax
	popl %ebx
	ret

# ------------------------------------------------------------------ vertices

# VTX: n = (w0>>12)&0xFF, end = (w0>>1)&0x7F, first = end - n
g_vtx:
	pushl %ebx
	pushl %esi
	pushl %edi
	pushl %ebp
	movl %eax, %ebp
	shrl $12, %ebp
	andl $0xFF, %ebp		# n
	movl %eax, %edi
	shrl $1, %edi
	andl $0x7F, %edi
	subl %ebp, %edi			# first
	js 9f
	leal (%edi,%ebp), %eax
	cmpl $NVTX, %eax
	ja 9f
	movl %edx, %eax
	call segaddr
	movl %eax, %esi			# source
	call update_mvp
	imull $VTX_SZ, %edi
	addl $vtx, %edi			# destination
	testl %ebp, %ebp
	jz 9f
1:	call load_vertex
	addl $16, %esi
	addl $VTX_SZ, %edi
	decl %ebp
	jnz 1b
9:	popl %ebp
	popl %edi
	popl %esi
	popl %ebx
	ret

# load_vertex(esi=guest vertex, edi=&vtx slot)
	.bss
lv_in:	.space 16			# x y z 1 as floats
lv_n:	.space 12
lv_c:	.space 12
	.text
load_vertex:
	xorl %ebx, %ebx
1:	leal (%esi,%ebx,2), %eax
	call rd16s
	movl %eax, fscratch
	fildl fscratch
	fstps lv_in(,%ebx,4)
	incl %ebx
	cmpl $3, %ebx
	jb 1b
	movl $0x3F800000, lv_in+12	# 1.0
	xorl %ebx, %ebx			# clip = in * MVP
2:	flds lv_in
	fmuls mvp(,%ebx,4)
	flds lv_in+4
	fmuls mvp+16(,%ebx,4)
	faddp
	flds lv_in+8
	fmuls mvp+32(,%ebx,4)
	faddp
	fadds mvp+48(,%ebx,4)
	fstps V_CLIP(%edi,%ebx,4)
	incl %ebx
	cmpl $4, %ebx
	jb 2b
	# texture coordinates (texels)
	leal 8(%esi), %eax
	call rd16s
	movl %eax, fscratch
	fildl fscratch
	fmuls tex_ss
	fstps V_S(%edi)
	leal 10(%esi), %eax
	call rd16s
	movl %eax, fscratch
	fildl fscratch
	fmuls tex_st
	fstps V_T(%edi)
	# colour, or lighting from the normal
	leal 15(%esi), %eax
	call rd8u
	movl %eax, fscratch
	fildl fscratch
	fstps V_RV+RV_ATTR+A_A*4(%edi)
	testl $G_LIGHTING, geom
	jnz 4f
	xorl %ebx, %ebx
3:	leal 12(%esi,%ebx), %eax
	call rd8u
	movl %eax, fscratch
	fildl fscratch
	fstps V_RV+RV_ATTR+A_R*4(%edi,%ebx,4)
	incl %ebx
	cmpl $3, %ebx
	jb 3b
	jmp 5f
4:	call light_vertex
5:	testl $G_FOG, geom
	jz 6f
	call fog_vertex
6:	jmp project

# light_vertex: colour = ambient + sum max(0, n'.l) * col, n' = n * MV
light_vertex:
	xorl %ebx, %ebx
1:	leal 12(%esi,%ebx), %eax	# normal bytes (signed)
	call rd8s
	movl %eax, fscratch
	fildl fscratch
	fstps lv_in(,%ebx,4)
	incl %ebx
	cmpl $3, %ebx
	jb 1b
	call mv_cur
	movl %eax, %ecx
	xorl %ebx, %ebx
2:	flds lv_in
	fmuls (%ecx,%ebx,4)
	flds lv_in+4
	fmuls 16(%ecx,%ebx,4)
	faddp
	flds lv_in+8
	fmuls 32(%ecx,%ebx,4)
	faddp
	fstps lv_n(,%ebx,4)
	incl %ebx
	cmpl $3, %ebx
	jb 2b
	flds lv_n			# normalise
	fmul %st(0), %st
	flds lv_n+4
	fmul %st(0), %st
	faddp
	flds lv_n+8
	fmul %st(0), %st
	faddp
	fsqrt
	fld %st(0)
	fcomps f_eps
	fnstsw %ax
	sahf
	jae 3f
	fstp %st(0)
	fld1
3:	fdivrs f_1
	xorl %ebx, %ebx
4:	flds lv_n(,%ebx,4)
	fmul %st(1), %st
	fstps lv_n(,%ebx,4)
	incl %ebx
	cmpl $3, %ebx
	jb 4b
	fstp %st(0)
	movl nlights, %eax		# start from the ambient light
	shll $5, %eax
	leal lights(%eax), %ecx
	xorl %ebx, %ebx
5:	flds (%ecx,%ebx,4)
	fstps lv_c(,%ebx,4)
	incl %ebx
	cmpl $3, %ebx
	jb 5b
	xorl %edx, %edx			# directional lights
6:	cmpl nlights, %edx
	jae 9f
	movl %edx, %ecx
	shll $5, %ecx
	addl $lights, %ecx
	flds lv_n
	fmuls 12(%ecx)
	flds lv_n+4
	fmuls 16(%ecx)
	faddp
	flds lv_n+8
	fmuls 20(%ecx)
	faddp
	fldz
	fcomp %st(1)
	fnstsw %ax
	sahf
	jae 8f				# n.l <= 0
	xorl %ebx, %ebx
7:	flds (%ecx,%ebx,4)
	fmul %st(1), %st
	fadds lv_c(,%ebx,4)
	fstps lv_c(,%ebx,4)
	incl %ebx
	cmpl $3, %ebx
	jb 7b
8:	fstp %st(0)
	incl %edx
	jmp 6b
9:	xorl %ebx, %ebx
10:	flds lv_c(,%ebx,4)
	fcoms f_255
	fnstsw %ax
	sahf
	jbe 11f
	fstp %st(0)
	flds f_255
11:	fstps V_RV+RV_ATTR+A_R*4(%edi,%ebx,4)
	incl %ebx
	cmpl $3, %ebx
	jb 10b
	ret

# fog_vertex: alpha = clamp(z/w * fog_mul + fog_off, 0, 255)
fog_vertex:
	flds V_CLIP+12(%edi)
	fld %st(0)
	fabs
	fcomps f_eps
	fnstsw %ax
	sahf
	jae 1f
	fstp %st(0)
	fld1
1:	fdivrs V_CLIP+8(%edi)		# z / w
	fimull fog_mul
	fiaddl fog_off
	fcoms f_0
	fnstsw %ax
	sahf
	jae 2f
	fstp %st(0)
	fldz
2:	fcoms f_255
	fnstsw %ax
	sahf
	jbe 3f
	fstp %st(0)
	flds f_255
3:	fstps V_RV+RV_ATTR+A_A*4(%edi)
	ret

# project(edi=&vtx) -- clip flags and the raster vertex
project:
	movl $0, V_FLAGS(%edi)
	flds V_CLIP+12(%edi)		# w
	fld %st(0)
	fadds V_CLIP+8(%edi)		# z + w < 0: behind the near plane
	fcomps f_0
	fnstsw %ax
	sahf
	jae 1f
	movl $1, V_FLAGS(%edi)
1:	fcoms f_eps			# (only z + w decides clipping; a tiny w
	fnstsw %ax			# just keeps the division finite)
	sahf
	jae 2f
	fstp %st(0)
	flds f_eps
2:	fdivrs f_1			# q = 1/w
	flds V_CLIP(%edi)		# x
	fmul %st(1), %st
	fmuls vp_scale
	fadds vp_trans
	fstps V_RV+RV_X(%edi)
	flds V_CLIP+4(%edi)		# y (screen y grows down)
	fmul %st(1), %st
	fmuls vp_scale+4
	fsubrs vp_trans+4
	fstps V_RV+RV_Y(%edi)
	flds V_CLIP+8(%edi)		# depth = (z/w * 0.5 + 0.5) * 65535
	fmul %st(1), %st
	fadds f_1
	fmuls f_32k
	fstps V_RV+RV_ATTR+A_Z*4(%edi)
	testl $OMH_PERSP, om_h		# without perspective q is 1
	jnz 3f
	fstp %st(0)
	fld1
3:	fsts V_RV+RV_ATTR+A_Q*4(%edi)
	flds V_S(%edi)
	fmul %st(1), %st
	fstps V_RV+RV_ATTR+A_SQ*4(%edi)
	fmuls V_T(%edi)
	fstps V_RV+RV_ATTR+A_TQ*4(%edi)
	ret

# MODIFYVTX: where = (w0>>16)&0xFF, vertex = (w0&0xFFFF)/2
g_modifyvtx:
	pushl %edi
	movl %eax, %ecx
	andl $0xFFFF, %ecx
	shrl $1, %ecx
	cmpl $NVTX, %ecx
	jae 9f
	imull $VTX_SZ, %ecx
	leal vtx(%ecx), %edi
	shrl $16, %eax
	andl $0xFF, %eax
	cmpl $0x10, %eax		# G_MWO_POINT_RGBA
	jne 2f
	xorl %ecx, %ecx
1:	roll $8, %edx
	movzbl %dl, %eax
	movl %eax, fscratch
	fildl fscratch
	fstps V_RV+RV_ATTR+A_R*4(%edi,%ecx,4)
	incl %ecx
	cmpl $4, %ecx
	jb 1b
	jmp 9f
2:	cmpl $0x14, %eax		# G_MWO_POINT_ST (s10.5)
	jne 9f
	movl %edx, %eax
	sarl $16, %eax
	movl %eax, fscratch
	fildl fscratch
	fmuls f_inv32
	fstps V_S(%edi)
	movswl %dx, %eax
	movl %eax, fscratch
	fildl fscratch
	fmuls f_inv32
	fstps V_T(%edi)
	call project
9:	popl %edi
	ret

	.section .rodata
f_inv32: .float 0.03125
	.text

# ------------------------------------------------------------------ triangles

g_tri1:
	jmp tri_from_w

g_tri2:					# TRI2 / QUAD: two triangles
	pushl %edx
	call tri_from_w
	popl %eax
	jmp tri_from_w

# tri_from_w(eax = word with three vertex indices * 2 in bits 23:0)
tri_from_w:
	pushl %ebx
	pushl %esi
	pushl %edi
	movl %eax, %ebx
	shrl $17, %eax
	andl $0x7F, %eax
	movl %ebx, %ecx
	shrl $9, %ecx
	andl $0x7F, %ecx
	movl %ebx, %edx
	shrl $1, %edx
	andl $0x7F, %edx
	cmpl $NVTX, %eax
	jae 9f
	cmpl $NVTX, %ecx
	jae 9f
	cmpl $NVTX, %edx
	jae 9f
	imull $VTX_SZ, %eax
	imull $VTX_SZ, %ecx
	imull $VTX_SZ, %edx
	addl $vtx, %eax
	addl $vtx, %ecx
	addl $vtx, %edx
	movl %edx, %ebx
	movl %ecx, %edx
	movl %ebx, %ecx
	call draw_tri			# eax, edx, ecx = v0 v1 v2
9:	popl %edi
	popl %esi
	popl %ebx
	ret

# draw_tri(eax, edx, ecx = &vtx)
	.bss
dt_v:	.space 12
	.text
draw_tri:
	pushl %ebx
	pushl %esi
	pushl %edi
	pushl %ebp
	movl %eax, dt_v
	movl %edx, dt_v+4
	movl %ecx, dt_v+8
	movl tex_tile, %ebx		# texrects may have moved the tile
	cmpl pp_tile, %ebx
	je 1f
	movl %ebx, pp_tile
	movl $1, pp_dirty
1:	movl V_FLAGS(%eax), %ebx
	movl V_FLAGS(%edx), %esi
	movl V_FLAGS(%ecx), %edi
	movl %ebx, %ebp
	andl %esi, %ebp
	andl %edi, %ebp
	jnz .Ldt_out			# all behind the near plane
	testl $G_SHADING_SMOOTH, geom	# flat: every vertex takes v0's colour
	jnz 2f
	pushl %ebx
	xorl %ebx, %ebx
3:	movl V_RV+RV_ATTR+A_R*4(%eax,%ebx,4), %ebp
	movl %ebp, V_RV+RV_ATTR+A_R*4(%edx,%ebx,4)
	movl %ebp, V_RV+RV_ATTR+A_R*4(%ecx,%ebx,4)
	incl %ebx
	cmpl $4, %ebx
	jb 3b
	popl %ebx
2:	orl %esi, %ebx
	orl %edi, %ebx
	jnz .Lclip
	call cull_test
	jc .Ldt_out
	movl dt_v, %eax
	movl dt_v+4, %edx
	movl dt_v+8, %ecx
	addl $V_RV, %eax
	addl $V_RV, %edx
	addl $V_RV, %ecx
	TSCP_BEGIN1
	call *rk_tri
	TSCP_END1 tscp_ras
.Ldt_out:
	popl %ebp
	popl %edi
	popl %esi
	popl %ebx
	ret

# cull_test(eax, edx, ecx) -> CF set to drop the triangle
# area < 0 on screen (y down) is front facing (counter-clockwise in the
# y-up clip space); verified against Paper Mario's back-culled models.
cull_test:
	movl geom, %ebx
	andl $G_CULL_FRONT|G_CULL_BACK, %ebx
	jz 9f
	.ifdef DEBUG
	testl $2, gfx_dbg_flags		# GFXDBG_NOCULL
	jnz 9f
	.endif
	flds V_RV+RV_X(%edx)
	fsubs V_RV+RV_X(%eax)
	flds V_RV+RV_Y(%ecx)
	fsubs V_RV+RV_Y(%eax)
	fmulp
	flds V_RV+RV_X(%ecx)
	fsubs V_RV+RV_X(%eax)
	flds V_RV+RV_Y(%edx)
	fsubs V_RV+RV_Y(%eax)
	fmulp
	fsubrp
	fcomps f_0
	pushl %eax
	fnstsw %ax
	sahf
	popl %eax
	jb 1f				# area < 0: front
	testl $G_CULL_BACK, %ebx
	jnz 8f
	jmp 9f
1:	testl $G_CULL_FRONT, %ebx
	jnz 8f
9:	clc
	ret
8:	stc
	ret

# .Lclip: Sutherland-Hodgman against z + w >= 0, then fan
.Lclip:
	movl dt_v, %eax
	movl %eax, poly_a
	movl dt_v+4, %eax
	movl %eax, poly_a+4
	movl dt_v+8, %eax
	movl %eax, poly_a+8
	movl $0, nclip
	xorl %ebx, %ebx			# output count
	xorl %esi, %esi			# edge index
.Lce:	cmpl $3, %esi
	jae .Lcdone
	movl poly_a(,%esi,4), %eax	# a = current, b = next
	leal 1(%esi), %ecx
	cmpl $3, %ecx
	jb 1f
	xorl %ecx, %ecx
1:	movl poly_a(,%ecx,4), %edx
	cmpl $0, V_FLAGS(%eax)
	jne 2f
	movl %eax, poly_b(,%ebx,4)	# a inside: keep
	incl %ebx
2:	movl V_FLAGS(%eax), %ecx
	xorl V_FLAGS(%edx), %ecx
	jz 3f				# no crossing
	call clip_edge			# eax=a edx=b -> eax = new vertex
	movl %eax, poly_b(,%ebx,4)
	incl %ebx
3:	incl %esi
	jmp .Lce
.Lcdone:
	cmpl $3, %ebx
	jb .Ldt_out
	movl %ebx, poly_n
	movl $2, %esi			# fan: (0, i-1, i)
4:	cmpl poly_n, %esi
	jae .Ldt_out
	movl poly_b, %eax
	movl poly_b-4(,%esi,4), %edx
	movl poly_b(,%esi,4), %ecx
	pushl %esi
	call cull_test
	jc 5f
	movl poly_b, %eax
	movl poly_b-4(,%esi,4), %edx
	movl poly_b(,%esi,4), %ecx
	addl $V_RV, %eax
	addl $V_RV, %edx
	addl $V_RV, %ecx
	TSCP_BEGIN1
	call *rk_tri
	TSCP_END1 tscp_ras
5:	popl %esi
	incl %esi
	jmp 4b

# clip_edge(eax=a, edx=b) -> eax = vertex on z + w = 0 between them
clip_edge:
	pushl %ebx
	pushl %edi
	movl nclip, %edi
	cmpl $8, %edi
	jb 1f
	xorl %edi, %edi
1:	incl nclip
	imull $VTX_SZ, %edi
	addl $clipv, %edi
	# t = da / (da - db), d = z + w
	flds V_CLIP+8(%eax)
	fadds V_CLIP+12(%eax)		# da
	flds V_CLIP+8(%edx)
	fadds V_CLIP+12(%edx)		# db da
	fsubr %st(1), %st		# da - db, da
	fdivrp				# t = da / (da - db)
	# lerp clip xyzw, colour, s, t
	.irp off, V_CLIP, V_CLIP+4, V_CLIP+8, V_CLIP+12, V_RV+RV_ATTR+A_R*4, V_RV+RV_ATTR+A_G*4, V_RV+RV_ATTR+A_B*4, V_RV+RV_ATTR+A_A*4, V_S, V_T
	flds \off(%edx)
	fsubs \off(%eax)
	fmul %st(1), %st
	fadds \off(%eax)
	fstps \off(%edi)
	.endr
	fstp %st(0)
	call project
	movl $0, V_FLAGS(%edi)		# on the plane: inside
	movl %edi, %eax
	popl %edi
	popl %ebx
	ret

	.ifdef DEBUG
	.data
n_gfxr:	.asciz "gfxA_rdram.bin"
n_gfxs:	.asciz "gfxA_spmem.bin"
	.endif

# ------------------------------------------------------------------ microcode id

	.set UC_F3DEX2, 0
	.set UC_S2DEX, 1
	.set UC_L3DEX, 2
	.bss
uc_last:	.space 4		# ucode_data of the last identified task
uc_kind:	.space 4
uc_warned:	.space 4
gfx_tab:	.space 4		# command table of the running microcode
	.text

# gfx_ucode_kind() -> eax = UC_*, from the "RSP Gfx ucode XXXXX" string in
# the task's ucode_data (scanned once per ucode_data address)
gfx_ucode_kind:
	movl spmem+0xFD8, %eax
	cmpl uc_last, %eax
	je 9f
	movl %eax, uc_last
	pushl %ebx
	movl spmem+0xFDC, %ebx		# ucode_data_size
	call uc_scan
	movl %eax, uc_kind
	popl %ebx
9:	movl uc_kind, %eax
	ret

# uc_scan(eax = ucode_data address, ebx = size) -> eax = UC_*
uc_scan:
	pushl %ebx
	pushl %esi
	pushl %edi
	movl $UC_F3DEX2, %edi
	andl $RDRAM_MASK, %eax
	movl %eax, %esi
	cmpl $0x1000, %ebx
	jbe 1f
	movl $0x1000, %ebx
1:	subl $20, %ebx
	jle 8f
2:	movl %esi, %eax			# "ucode " then the name, or "S2D" anywhere
	call gbyte
	cmpb $'S', %al
	jne 6f
	leal 1(%esi), %eax
	call gbyte
	cmpb $'2', %al
	jne 3f
	leal 2(%esi), %eax
	call gbyte
	cmpb $'D', %al
	jne 3f
	movl $UC_S2DEX, %edi
	jmp 8f
6:	cmpb $'u', %al
	jne 3f
	leal 1(%esi), %eax
	call gbyte
	cmpb $'c', %al
	jne 3f
	leal 6(%esi), %eax
	call gbyte
	cmpb $'S', %al
	je 4f
	cmpb $'L', %al
	je 5f
	jmp 8f
4:	leal 7(%esi), %eax
	call gbyte
	cmpb $'2', %al
	jne 8f
	movl $UC_S2DEX, %edi
	jmp 8f
5:	leal 7(%esi), %eax
	call gbyte
	cmpb $'3', %al
	jne 8f
	movl $UC_L3DEX, %edi
	jmp 8f
3:	incl %esi
	decl %ebx
	jnz 2b
8:	movl %edi, %eax
	popl %edi
	popl %esi
	popl %ebx
	ret

gbyte:					# eax = guest RDRAM address -> al
	xorl $3, %eax
	andl $RDRAM_MASK, %eax
	movb rdram(%eax), %al
	ret

# ------------------------------------------------------------------ S2DEX backgrounds

# BG_COPY (0A) / BG_1CYC (09): w1 = uObjBg.  Fields (guest halfwords):
# imageX u10.5, imageW u10.2, frameX s10.2, frameW u10.2, the same four for
# Y, imagePtr, imageLoad, fmt/siz bytes, imagePal, imageFlip, and for
# BG_1CYC scaleW/scaleH u5.10.  The image wraps at its size; the frame is
# clipped to the scissor.  RGBA16 images only (OoT's JPEG backgrounds).
	.bss
bg_s:		.space 4		# struct address
bg_iw:		.space 4		# image size in pixels
bg_ih:		.space 4
bg_ix:		.space 4		# image origin, 1/1024 pixel
bg_iy:		.space 4
bg_fx:		.space 4		# frame origin, pixels
bg_fy:		.space 4
bg_x0:		.space 4		# clipped frame [x0, x1) x [y0, y1)
bg_x1:		.space 4
bg_y0:		.space 4
bg_y1:		.space 4
bg_sw:		.space 4		# source step per pixel, 1/1024
bg_sh:		.space 4
bg_img:		.space 4
bg_flip:	.space 4
bg_row:		.space 4		# source row address
	.text

bg_h:					# eax = halfword index -> eax (u16)
	leal (%eax,%eax), %eax
	addl bg_s, %eax
	xorl $2, %eax
	andl $RDRAM_MASK, %eax
	movzwl rdram(%eax), %eax
	ret

g_bg:
	pushl %ebx
	pushl %esi
	pushl %edi
	pushl %ebp
	shrl $24, %eax
	movl %eax, %ebx			# 9 = scaled, 10 = copy
	movl %edx, %eax
	call segaddr
	movl %eax, bg_s
	leal 22(%eax), %ecx		# fmt, siz bytes at +22, +23
	xorl $3, %ecx
	andl $RDRAM_MASK, %ecx
	movzbl rdram(%ecx), %ecx
	leal 23(%eax), %edx
	xorl $3, %edx
	andl $RDRAM_MASK, %edx
	movzbl rdram(%edx), %edx
	testl %ecx, %ecx		# RGBA
	jnz .Lbg_fmt
	cmpl $2, %edx			# 16b
	jne .Lbg_fmt
	movl bg_s, %eax
	addl $16, %eax
	andl $RDRAM_MASK & ~3, %eax
	movl rdram(%eax), %eax
	call segaddr
	movl %eax, bg_img
	movl $13, %eax
	call bg_h
	andl $1, %eax			# G_BG_FLAG_FLIPS
	movl %eax, bg_flip
	movl $1024, bg_sw
	movl $1024, bg_sh
	cmpl $9, %ebx
	jne 1f
	movl $14, %eax
	call bg_h
	movl %eax, bg_sw
	movl $15, %eax
	call bg_h
	movl %eax, bg_sh
1:	xorl %eax, %eax			# imageX << 5
	call bg_h
	shll $5, %eax
	movl %eax, bg_ix
	movl $4, %eax
	call bg_h
	shll $5, %eax
	movl %eax, bg_iy
	movl $1, %eax
	call bg_h
	shrl $2, %eax
	jz .Lbg_out
	movl %eax, bg_iw
	movl $5, %eax
	call bg_h
	shrl $2, %eax
	jz .Lbg_out
	movl %eax, bg_ih
	movl $2, %eax			# frame x: s10.2
	call bg_h
	movswl %ax, %esi
	movl $3, %eax
	call bg_h
	leal (%esi,%eax), %edi
	sarl $2, %esi
	sarl $2, %edi
	movl %esi, bg_fx
	cmpl sc_x0, %esi
	jge 2f
	movl sc_x0, %esi
2:	cmpl sc_x1, %edi
	jle 3f
	movl sc_x1, %edi
3:	movl %esi, bg_x0
	movl %edi, bg_x1
	movl $6, %eax
	call bg_h
	movswl %ax, %esi
	movl $7, %eax
	call bg_h
	leal (%esi,%eax), %edi
	sarl $2, %esi
	sarl $2, %edi
	movl %esi, bg_fy
	cmpl sc_y0, %esi
	jge 4f
	movl sc_y0, %esi
4:	cmpl sc_y1, %edi
	jle 5f
	movl sc_y1, %edi
5:	movl %esi, bg_y0
	movl %edi, bg_y1
	movl bg_y0, %ebp		# ebp = screen y
.Lbg_y:
	cmpl bg_y1, %ebp
	jge .Lbg_out
	movl %ebp, %eax			# ty = (iy + (y - fy) * sh) >> 10 mod ih
	subl bg_fy, %eax
	imull bg_sh, %eax
	addl bg_iy, %eax
	shrl $10, %eax
	xorl %edx, %edx
	divl bg_ih
	movl %edx, %eax
	imull bg_iw, %eax
	addl %eax, %eax
	addl bg_img, %eax
	movl %eax, bg_row
	movl bg_x0, %ebx		# ebx = screen x
.Lbg_x:
	cmpl bg_x1, %ebx
	jge .Lbg_next
	movl %ebx, %eax			# tx
	subl bg_fx, %eax
	imull bg_sw, %eax
	addl bg_ix, %eax
	shrl $10, %eax
	xorl %edx, %edx
	divl bg_iw
	cmpl $0, bg_flip
	je 6f
	notl %edx
	addl bg_iw, %edx		# iw - 1 - tx
6:	leal (%edx,%edx), %eax
	addl bg_row, %eax
	xorl $2, %eax
	andl $RDRAM_MASK, %eax
	movzwl rdram(%eax), %esi	# RGBA5551
	movl %ebp, %eax			# destination
	imull cimg_w, %eax
	addl %ebx, %eax
	cmpl $3, cimg_size
	je 7f
	addl %eax, %eax
	addl cimg_addr, %eax
	xorl $2, %eax
	andl $RDRAM_MASK, %eax
	movw %si, rdram(%eax)
	jmp 8f
7:	shll $2, %eax			# 32 bpp: expand to RGBA8888
	addl cimg_addr, %eax
	andl $RDRAM_MASK & ~3, %eax
	movl %esi, %edx
	shrl $11, %edx			# r
	shll $27, %edx
	movl %esi, %ecx
	shrl $6, %ecx
	andl $31, %ecx
	shll $19, %ecx
	orl %ecx, %edx
	movl %esi, %ecx
	shrl $1, %ecx
	andl $31, %ecx
	shll $11, %ecx
	orl %ecx, %edx
	testl $1, %esi
	jz 9f
	orl $0xFF, %edx
9:	movl %edx, rdram(%eax)
8:	incl %ebx
	jmp .Lbg_x
.Lbg_next:
	incl %ebp
	jmp .Lbg_y
.Lbg_fmt:
	.ifdef DEBUG
	cmpl $0, bg_warned
	jne .Lbg_out
	movl $1, bg_warned
	DMSG "gfx: background format not supported\n"
	.endif
.Lbg_out:
	popl %ebp
	popl %edi
	popl %esi
	popl %ebx
	ret
	.ifdef DEBUG
	.bss
bg_warned:	.space 4
	.text
	.endif
