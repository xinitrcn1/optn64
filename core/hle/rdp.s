# optn64 core: RDP state, TMEM loads and RDP-level commands.
#
# Commands arrive from the F3DEX2 interpreter (gfx.s) or from a DP command
# list (rdp_run_dp).  Drawing goes to raster.s.  Approximate HLE: the
# result is meant to look right, not to match the RDP bit for bit.
#
# TMEM is kept in guest byte order (byte i of TMEM at tmem+i); RDRAM is
# word-native, so guest byte a of RDRAM is rdram[a^3].

	.include "defs.inc"
	.include "rdp.inc"

	.set RDRAM_MASK, 0x007FFFFF

	.bss
	.balign 64
	.globl tiles, tmem
	.globl om_h, om_l, cc_w0, cc_w1, fill_color, prim_lod, prim_z
	.globl sc_x0, sc_y0, sc_x1, sc_y1, cimg_addr, cimg_size, cimg_w
	.globl zimg_addr, rdp_half1, rdp_half2, pp_dirty, px
tiles:		.space 8*TILE_SZ
tmem:		.space 4096
px:		.space S_COUNT*4	# pixel input slots (raster.s)
om_h:		.space 4
om_l:		.space 4
cc_w0:		.space 4
cc_w1:		.space 4
fill_color:	.space 4
fog_c:		.space 4
blend_c:	.space 4
prim_lod:	.space 4
prim_z:		.space 4		# 16-bit depth for Z source = primitive
sc_x0:		.space 4		# scissor in whole pixels, [x0, x1)
sc_y0:		.space 4
sc_x1:		.space 4
sc_y1:		.space 4
cimg_addr:	.space 4
cimg_size:	.space 4		# 2 = 16 bpp, 3 = 32 bpp
cimg_w:		.space 4
zimg_addr:	.space 4
timg_addr:	.space 4
timg_size:	.space 4
timg_w:		.space 4
rdp_half1:	.space 4		# texture rectangle s/t and ds/dt words
rdp_half2:	.space 4
pp_dirty:	.space 4		# pixel pipeline must be re-derived
	.globl tmem_gen, tlut_gen
tmem_gen:	.space 4		# TMEM loads so far
tlut_gen:	.space 4		# loads that may write TMEM's upper half
					# (the TLUT: raster.s's decoded palette)
	.globl fog_c, blend_c, timg_addr

	.text

# rdp_init
	.globl rdp_init
rdp_init:
	movl $0xFFFFFFFF, px+S_ONE*4
	movl $0, px+S_ZERO*4
	movl $1, pp_dirty
	movl $320, sc_x1
	movl $240, sc_y1
	ret

# rdp_cmd(eax=w0, edx=w1) -- one RDP command (addresses already physical)
	.globl rdp_cmd
rdp_cmd:
	movl %eax, %ecx
	shrl $24, %ecx
	subl $0xE4, %ecx
	jb 1f
	jmp *rdp_tab(,%ecx,4)
1:	ret

	.section .rodata
	.balign 4
rdp_tab:
	.long rc_texrect, rc_texrectflip, rc_nop, rc_nop	# E4-E7
	.long rc_nop, rc_nop, rc_nop, rc_nop			# E8-EB
	.long rc_nop, rc_scissor, rc_primdepth, rc_othermode	# EC-EF
	.long rc_loadtlut, rc_nop, rc_tilesize, rc_loadblock	# F0-F3
	.long rc_loadtile, rc_settile, rc_fillrect, rc_fillcolor # F4-F7
	.long rc_fogcolor, rc_blendcolor, rc_primcolor, rc_envcolor # F8-FB
	.long rc_combine, rc_timg, rc_zimg, rc_cimg		# FC-FF
	.text

rc_nop:
	ret

# colours: w1 = R<<24 | G<<16 | B<<8 | A  ->  bytes R,G,B,A
rc_fogcolor:
	bswapl %edx
	movl %edx, fog_c
	jmp dirty
rc_blendcolor:
	bswapl %edx
	movl %edx, blend_c
	jmp dirty
rc_primcolor:
	andl $0xFF, %eax
	movl %eax, prim_lod
	imull $0x01010101, %eax
	movl %eax, px+S_PLODF*4
	bswapl %edx
	movl %edx, px+S_PRIM*4
	shrl $24, %edx
	imull $0x01010101, %edx
	movl %edx, px+S_PRIMA*4
	ret
rc_envcolor:
	bswapl %edx
	movl %edx, px+S_ENV*4
	shrl $24, %edx
	imull $0x01010101, %edx
	movl %edx, px+S_ENVA*4
	ret
rc_fillcolor:
	movl %edx, fill_color
	ret
rc_combine:
	andl $0x00FFFFFF, %eax
	movl %eax, cc_w0
	movl %edx, cc_w1
	jmp dirty
rc_othermode:
	andl $0x00FFFFFF, %eax
	movl %eax, om_h
	movl %edx, om_l
	jmp dirty
	.globl dirty
dirty:
	movl $1, pp_dirty
	ret

rc_primdepth:
	shrl $16, %edx			# 15-bit z -> 16-bit
	andl $0x7FFF, %edx
	addl %edx, %edx
	movl %edx, prim_z
	ret

rc_scissor:
	movl %eax, %ecx			# ulx, uly in 10.2
	shrl $14, %ecx
	andl $0x3FF, %ecx
	movl %ecx, sc_x0
	movl %eax, %ecx
	shrl $2, %ecx
	andl $0x3FF, %ecx
	movl %ecx, sc_y0
	movl %edx, %ecx			# lrx, lry
	shrl $14, %ecx
	andl $0x3FF, %ecx
	movl %ecx, sc_x1
	movl %edx, %ecx
	shrl $2, %ecx
	andl $0x3FF, %ecx
	movl %ecx, sc_y1
	ret

# image addresses: size (w0>>19)&3, width (w0&0xFFF)+1
rc_timg:
	andl $RDRAM_MASK, %edx
	movl %edx, timg_addr
	movl %eax, %ecx
	shrl $19, %ecx
	andl $3, %ecx
	movl %ecx, timg_size
	andl $0xFFF, %eax
	incl %eax
	movl %eax, timg_w
	ret
rc_cimg:
	andl $RDRAM_MASK, %edx
	movl %edx, cimg_addr
	movl %eax, %ecx
	shrl $19, %ecx
	andl $3, %ecx
	movl %ecx, cimg_size
	andl $0xFFF, %eax
	incl %eax
	movl %eax, cimg_w
	jmp dirty
rc_zimg:
	andl $RDRAM_MASK, %edx
	movl %edx, zimg_addr
	ret

# tile(eax=w1 bits 26:24) -> ecx = &tiles[n]
	.macro TILEPTR src
	movl \src, %ecx
	shrl $24, %ecx
	andl $7, %ecx
	shll $6, %ecx
	addl $tiles, %ecx
	.endm

rc_settile:
	TILEPTR %edx
	pushl %ebx
	movl %eax, %ebx
	shrl $21, %ebx
	andl $7, %ebx
	movb %bl, T_FMT(%ecx)
	movl %eax, %ebx
	shrl $19, %ebx
	andl $3, %ebx
	movb %bl, T_SIZE(%ecx)
	movl %eax, %ebx
	shrl $9, %ebx
	andl $0x1FF, %ebx
	shll $3, %ebx
	movl %ebx, T_LINE(%ecx)
	movl %eax, %ebx
	andl $0x1FF, %ebx
	shll $3, %ebx
	movl %ebx, T_TMEM(%ecx)
	movl %edx, %ebx
	shrl $20, %ebx
	andl $0xF, %ebx
	movl %ebx, T_PAL(%ecx)
	movl %edx, %ebx
	shrl $18, %ebx
	andl $3, %ebx
	movb %bl, T_CMT(%ecx)
	movl %edx, %ebx
	shrl $14, %ebx
	andl $0xF, %ebx
	movb %bl, T_MASKT(%ecx)
	movl %edx, %ebx
	shrl $10, %ebx
	andl $0xF, %ebx
	movb %bl, T_SHIFTT(%ecx)
	movl %edx, %ebx
	shrl $8, %ebx
	andl $3, %ebx
	movb %bl, T_CMS(%ecx)
	movl %edx, %ebx
	shrl $4, %ebx
	andl $0xF, %ebx
	movb %bl, T_MASKS(%ecx)
	movl %edx, %ebx
	andl $0xF, %ebx
	movb %bl, T_SHIFTS(%ecx)
	popl %ebx
	jmp dirty

# set_rect(ecx=tile, eax=w0, edx=w1): uls/ult from w0, lrs/lrt from w1
set_rect:
	pushl %ebx
	movl %eax, %ebx
	shrl $12, %ebx
	andl $0xFFF, %ebx
	movl %ebx, T_ULS(%ecx)
	movl %eax, %ebx
	andl $0xFFF, %ebx
	movl %ebx, T_ULT(%ecx)
	movl %edx, %ebx
	shrl $12, %ebx
	andl $0xFFF, %ebx
	movl %ebx, T_LRS(%ecx)
	subl T_ULS(%ecx), %ebx
	sarl $2, %ebx
	movl %ebx, T_CLAMPS(%ecx)
	movl %edx, %ebx
	andl $0xFFF, %ebx
	movl %ebx, T_LRT(%ecx)
	subl T_ULT(%ecx), %ebx
	sarl $2, %ebx
	movl %ebx, T_CLAMPT(%ecx)
	popl %ebx
	ret

rc_tilesize:
	TILEPTR %edx
	call set_rect
	jmp dirty

# rdram_byte(eax=guest addr) -> al
	.macro RBYTE addr, dst
	movl \addr, \dst
	andl $RDRAM_MASK, \dst
	xorl $3, \dst
	movzbl rdram(\dst), \dst
	.endm

# LOADBLOCK: (lrs-uls+1) texels from TIMG row ult, column uls, into TMEM at
# tile.tmem; every 64-bit word w is on line (w*dxt)>>11, odd lines swapped.
rc_loadblock:
	call *rk_tload			# raster kernel: TMEM about to load from TIMG
	incl tmem_gen
	pushl %ebx
	pushl %esi
	pushl %edi
	pushl %ebp
	TILEPTR %edx
	pushl %ecx			# 8(%esp): tile
	pushl %edx			# 4(%esp): w1, later dxt
	pushl %eax			# (%esp): w0
	call set_rect
	cmpl $3, timg_size
	je .Lblock32
	movl (%esp), %eax
	movl %eax, %esi			# source = timg + (ult*w + uls) << size >> 1
	andl $0xFFF, %esi		# ult
	imull timg_w, %esi
	movl %eax, %ebx
	shrl $12, %ebx
	andl $0xFFF, %ebx		# uls
	addl %ebx, %esi
	movl timg_size, %ecx
	shll %cl, %esi
	shrl $1, %esi
	addl timg_addr, %esi
	movl 4(%esp), %ebp		# 64-bit words = ((lrs-uls+1) << size >> 1 + 7) / 8
	shrl $12, %ebp
	andl $0xFFF, %ebp
	subl %ebx, %ebp
	incl %ebp
	shll %cl, %ebp
	shrl $1, %ebp
	addl $7, %ebp
	shrl $3, %ebp
	andl $0xFFF, 4(%esp)		# dxt
	movl 8(%esp), %ecx
	movl T_TMEM(%ecx), %edi
	leal 8(%edi,%ebp,8), %eax	# into the upper half (+ a swap's slack)?
	cmpl $0x800, %eax
	jbe 1f
	incl tlut_gen
1:	xorl %ebx, %ebx			# word index
	testl $3, %esi
	jz .Llb_fast
1:	cmpl %ebp, %ebx
	jae 9f
	movl %ebx, %eax			# line = (w * dxt) >> 11; odd: swap words
	imull 4(%esp), %eax
	shrl $11, %eax
	andl $1, %eax
	shll $2, %eax
	movl $8, %ecx
2:	RBYTE %esi, %edx
	pushl %ecx
	movl %edi, %ecx
	xorl %eax, %ecx
	andl $0xFFF, %ecx
	movb %dl, tmem(%ecx)
	popl %ecx
	incl %esi
	incl %edi
	decl %ecx
	jnz 2b
	incl %ebx
	jmp 1b
.Llb_fast:				# word-aligned source: 32 bits at a time,
	testl %ebp, %ebp		# the line from a running w * dxt
	jz 9f
	movl %ebx, %eax			# odd line: swap words
	shrl $11, %eax
	andl $1, %eax
	shll $2, %eax
	addl 4(%esp), %ebx
	.rept 2
	movl %esi, %edx
	andl $RDRAM_MASK, %edx
	movl rdram(%edx), %edx
	bswapl %edx			# guest byte order, as TMEM keeps it
	movl %edi, %ecx
	xorl %eax, %ecx
	andl $0xFFF, %ecx
	movl %edx, tmem(%ecx)
	addl $4, %esi
	addl $4, %edi
	.endr
	decl %ebp
	jmp .Llb_fast
9:	addl $12, %esp
	popl %ebp
	popl %edi
	popl %esi
	popl %ebx
	jmp dirty

# 32-bit LOADBLOCK: texel i (R,G,B,A) goes to the split TMEM layout,
# RG at tmem + 2i, BA at 0x800 + tmem + 2i; odd lines (by dxt per 64-bit
# word of a half) are word-swapped.
.Lblock32:
	incl tlut_gen			# (B,A in the upper half)
	movl (%esp), %eax
	movl %eax, %esi			# source texel index = ult*w + uls
	andl $0xFFF, %esi
	imull timg_w, %esi
	movl %eax, %ebx
	shrl $12, %ebx
	andl $0xFFF, %ebx
	addl %ebx, %esi
	shll $2, %esi
	addl timg_addr, %esi
	movl 4(%esp), %ebp		# texels = lrs - uls + 1
	shrl $12, %ebp
	andl $0xFFF, %ebp
	subl %ebx, %ebp
	incl %ebp
	andl $0xFFF, 4(%esp)		# dxt
	movl 8(%esp), %ecx
	movl T_TMEM(%ecx), %edi
	xorl %ebx, %ebx			# texel index
1:	cmpl %ebp, %ebx
	jae 9b
	movl %ebx, %eax			# line of this half-word: ((i/4) * dxt) >> 11
	shrl $2, %eax
	imull 4(%esp), %eax
	shrl $11, %eax
	andl $1, %eax
	shll $2, %eax
	leal (%edi,%ebx,2), %ecx
	xorl %eax, %ecx
	movl %esi, %eax
	andl $RDRAM_MASK & ~3, %eax
	movl rdram(%eax), %eax		# R<<24 | G<<16 | B<<8 | A
	call put32
	addl $4, %esi
	incl %ebx
	jmp 1b

# put32(ecx=low-half byte offset, eax=texel) -- split RG / BA store
put32:
	andl $0x7FE, %ecx
	roll $8, %eax			# G B A R
	movb %al, tmem(%ecx)		# R
	roll $8, %eax			# B A R G
	movb %al, tmem+1(%ecx)		# G
	roll $8, %eax			# A R G B
	movb %al, tmem+0x800(%ecx)	# B
	roll $8, %eax			# R G B A
	movb %al, tmem+0x801(%ecx)	# A
	ret

# LOADTILE: rectangle [uls..lrs] x [ult..lrt] of TIMG into TMEM rows of
# tile.line bytes; odd rows word-swapped.
rc_loadtile:
	call *rk_tload
	incl tmem_gen
	TILEPTR %edx
	pushl %ebx
	pushl %esi
	pushl %edi
	pushl %ebp
	call set_rect
	movl %ecx, %ebp			# ebp = tile
	movl T_ULT(%ebp), %ebx
	shrl $2, %ebx			# ebx = row (absolute)
	subl $8, %esp			# 0: rows left, 4: bytes per row
	movl T_LRT(%ebp), %eax
	shrl $2, %eax
	subl %ebx, %eax
	incl %eax
	movl %eax, (%esp)
	movl T_LRS(%ebp), %eax
	shrl $2, %eax
	movl T_ULS(%ebp), %edx
	shrl $2, %edx
	subl %edx, %eax
	incl %eax
	movl timg_size, %ecx
	shll %cl, %eax
	shrl $1, %eax
	movl %eax, 4(%esp)
	cmpl $3, timg_size		# into the upper half? (32-bit: B,A are)
	je 2f
	movl (%esp), %eax		# end = tmem + (rows - 1) * line + bytes
	decl %eax
	imull T_LINE(%ebp), %eax
	addl T_TMEM(%ebp), %eax
	addl 4(%esp), %eax
	addl $8, %eax			# (a swap's slack)
	cmpl $0x800, %eax
	jbe 3f
2:	incl tlut_gen
3:	xorl %edi, %edi			# row number within the tile
1:	cmpl $0, (%esp)
	je 9f
	movl %ebx, %esi			# src = timg + (row*w + uls) << size >> 1
	imull timg_w, %esi
	movl T_ULS(%ebp), %eax
	shrl $2, %eax
	addl %eax, %esi
	movl timg_size, %ecx
	shll %cl, %esi
	shrl $1, %esi
	addl timg_addr, %esi
	movl %edi, %edx			# dst = tmem + row * line
	imull T_LINE(%ebp), %edx
	addl T_TMEM(%ebp), %edx
	movl %edi, %eax
	andl $1, %eax
	shll $2, %eax			# odd row: swap 32-bit words
	cmpl $3, timg_size
	je .Lrow32
	movl 4(%esp), %ecx		# word-aligned source and length: 32 bits
	testl $3, %ecx			# at a time
	jnz 6f
	testl $3, %esi
	jnz 6f
	shrl $2, %ecx
	jz 3f
	pushl %ebx
	pushl %edi
	movl %esi, %edi
7:	movl %edi, %ebx
	andl $RDRAM_MASK, %ebx
	movl rdram(%ebx), %ebx
	bswapl %ebx			# guest byte order, as TMEM keeps it
	movl %edx, %esi
	xorl %eax, %esi
	andl $0xFFF, %esi
	movl %ebx, tmem(%esi)
	addl $4, %edi
	addl $4, %edx
	decl %ecx
	jnz 7b
	popl %edi
	popl %ebx
	jmp 3f
6:	xorl %ecx, %ecx
2:	cmpl 4(%esp), %ecx
	jae 3f
	pushl %ecx
	pushl %edx
	leal (%esi,%ecx), %edx
	RBYTE %edx, %edx
	movl (%esp), %ecx
	addl 4(%esp), %ecx
	xorl %eax, %ecx
	andl $0xFFF, %ecx
	movb %dl, tmem(%ecx)
	popl %edx
	popl %ecx
	incl %ecx
	jmp 2b
3:	incl %ebx
	incl %edi
	decl (%esp)
	jmp 1b
.Lrow32:				# 32-bit: texel s -> RG at row + 2s, BA in the high half
	pushl %ebx
	movl %edx, %ebx			# row base in the low half
	xorl %ecx, %ecx			# byte index in the source row
4:	cmpl 8(%esp), %ecx
	jae 5f
	pushl %ecx
	pushl %eax
	movl %ecx, %edx			# tmem offset = row + (byte/4)*2, swapped
	shrl $1, %edx
	addl %ebx, %edx
	xorl %eax, %edx
	leal (%esi,%ecx), %eax
	andl $RDRAM_MASK & ~3, %eax
	movl rdram(%eax), %eax
	movl %edx, %ecx
	call put32
	popl %eax
	popl %ecx
	addl $4, %ecx
	jmp 4b
5:	popl %ebx
	jmp 3b
9:	addl $8, %esp
	popl %ebp
	popl %edi
	popl %esi
	popl %ebx
	jmp dirty

# LOADTLUT: 16-bit entries uls..lrs of TIMG to TMEM at tile.tmem, one
# entry per 64-bit word (the hardware quadruples them; we keep the first).
rc_loadtlut:
	call *rk_tload
	incl tmem_gen
	incl tlut_gen
	TILEPTR %edx
	pushl %ebx
	pushl %esi
	pushl %edi
	movl T_TMEM(%ecx), %edi
	movl %eax, %ebx
	shrl $14, %ebx
	andl $0x3FF, %ebx		# first entry
	shrl $14, %edx
	andl $0x3FF, %edx		# last entry
	subl %ebx, %edx
	incl %edx
	leal (%ebx,%ebx), %esi
	addl timg_addr, %esi
1:	RBYTE %esi, %eax
	movl %edi, %ecx
	andl $0xFFF, %ecx
	movb %al, tmem(%ecx)
	leal 1(%esi), %eax
	RBYTE %eax, %eax
	movb %al, tmem+1(%ecx)
	addl $2, %esi
	addl $8, %edi
	decl %edx
	jnz 1b
	popl %edi
	popl %esi
	popl %ebx
	jmp dirty

# FILLRECT: w0 = lrx,lry (10.2), w1 = ulx,uly
rc_fillrect:
	movl %eax, %ecx
	shrl $14, %ecx
	andl $0x3FF, %ecx		# lrx
	pushl %ecx
	shrl $2, %eax
	andl $0x3FF, %eax		# lry
	pushl %eax
	movl %edx, %ecx
	shrl $14, %ecx
	andl $0x3FF, %ecx		# ulx
	pushl %ecx
	shrl $2, %edx
	andl $0x3FF, %edx		# uly
	pushl %edx
	TSCP_BEGIN1
	call *rk_fillrect		# (esp): uly ulx lry lrx
	TSCP_END1 tscp_ras
	addl $16, %esp
	ret

# TEXRECT: w0 = lrx,lry; w1 = tile, ulx, uly; halves = s,t / dsdx,dtdy
rc_texrect:
	xorl %ecx, %ecx
	jmp 1f
rc_texrectflip:
	movl $1, %ecx
1:	pushl %ecx			# flip
	movl %edx, %ecx
	shrl $24, %ecx
	andl $7, %ecx
	pushl %ecx			# tile
	movl %eax, %ecx
	shrl $12, %ecx
	andl $0xFFF, %ecx
	pushl %ecx			# lrx 10.2
	andl $0xFFF, %eax
	pushl %eax			# lry
	movl %edx, %ecx
	shrl $12, %ecx
	andl $0xFFF, %ecx
	pushl %ecx			# ulx
	andl $0xFFF, %edx
	pushl %edx			# uly
	TSCP_BEGIN1
	call *rk_texrect		# (esp): uly ulx lry lrx tile flip
	TSCP_END1 tscp_ras
	addl $24, %esp
	ret

# rdp_run_dp -- execute the DP command list [DPC_START, DPC_END) in RDRAM
	.globl rdp_run_dp
rdp_run_dp:
	pushl %esi
	movl dp_regs+2*4, %esi		# CURRENT
1:	cmpl dp_regs+4, %esi		# END
	jae 9f
	.ifdef DOS
	call snd_tick			# the sound card's ring (core/dos/snd.s)
	.endif
	movl %esi, %eax
	andl $RDRAM_MASK & ~7, %eax
	movl rdram(%eax), %ecx		# w0
	movl rdram+4(%eax), %edx	# w1
	movl %ecx, %eax
	shrl $24, %eax
	andl $0x3F, %eax
	cmpl $0x24, %eax		# texture rectangle: 128 bits
	je 2f
	cmpl $0x25, %eax
	je 2f
	movl %ecx, %eax
	orl $0xC0000000, %eax
	addl $8, %esi
	call rdp_cmd
	jmp 1b
2:	movl %esi, %eax
	andl $RDRAM_MASK & ~7, %eax
	pushl %ecx
	movl rdram+8(%eax), %ecx	# DP form: s,t then dsdx,dtdy in one word pair
	movl %ecx, rdp_half1
	movl rdram+12(%eax), %ecx
	movl %ecx, rdp_half2
	popl %eax
	orl $0xC0000000, %eax
	addl $16, %esi
	call rdp_cmd
	jmp 1b
9:	movl %esi, dp_regs+2*4
	popl %esi
	ret
