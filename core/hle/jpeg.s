# optn64 core: JPEG microcode HLE (RSP task type 4).
#
# Ocarina of Time decodes its pre-rendered room backgrounds with a JPEG
# split between CPU and RSP: the CPU Huffman-decodes macroblocks of
# quantised coefficients into a buffer, and the RSP task dequantises,
# reorders (zig-zag), runs the 8x8 inverse DCT, converts YUV to RGBA5551
# and writes the 16x16 (mode 2, 4:2:0) or 16x8 (mode 0, 4:2:2) tile back
# in place.  The same ucode is in Pokemon Stadium 1/2.  The microcode is
# recognised by the byte sum of its first 0xF80/2 bytes, and the
# semantics follow mupen64plus-rsp-hle jpeg.c (jpeg_decode_PS,
# https://github.com/mupen64plus/mupen64plus-rsp-hle, GPL-2.0); this is
# an independent i686 implementation.  The IDCT is the factorised one of
# Loeffler, Ligtenberg & Moschytz, "Practical fast 1-D DCT algorithms with
# 11 multiplications", ICASSP 1989, evaluated on the x87 as in the
# reference (C casts truncate, so the task runs with RC = chop).
#
# Other type-4 tasks are not decoded: OoT's "StoreVe12" (sum 0x278) has
# nothing to emulate.

	.include "defs.inc"

	.set RDMASK,	0x007FFFFF
	.set SUM_PS,	0x2CAA6		# OoT, Pokemon Stadium 1/2: RGBA output

	.bss
	.balign 16
jq:	.space 3*64*2			# quantisation tables (host s16)
jmb:	.space 6*64*2			# macroblock (host s16)
jtmp:	.space 64*2			# zig-zag reordered subblock
jblk:	.space 64*4			# IDCT intermediate (float)
jx:	.space 8*4			# one IDCT input/output vector (float)
jt:	.space 16*4			# IDCT temporaries
jaddr:	.space 4
jcount:	.space 4
jmode:	.space 4
jsbn:	.space 4			# subblocks per macroblock

	.section .rodata
	.balign 4
j_c3:	.float 1.175875602
j_c6:	.float 0.541196100
j_k:	.float 0.765366865, -1.847759065, -0.390180644, -1.961570561
	.float 1.501321110, 2.053119869, 3.072711027, 0.298631336
	.float -0.899976223, -2.562915448
j_2048:	.float 2048.0
	.balign 8
j_rv:	.double 1.4025
j_gu:	.double -0.3443
j_gv:	.double -0.7144
j_bu:	.double 1.7729
j_zz:	.byte  0,  1,  5,  6, 14, 15, 27, 28
	.byte  2,  4,  7, 13, 16, 26, 29, 42
	.byte  3,  8, 12, 17, 25, 30, 41, 43
	.byte  9, 11, 18, 24, 31, 40, 44, 53
	.byte 10, 19, 23, 32, 39, 45, 52, 54
	.byte 20, 22, 33, 38, 46, 51, 55, 60
	.byte 21, 34, 37, 47, 50, 56, 59, 61
	.byte 35, 36, 48, 49, 57, 58, 62, 63

	.text

# jrd16(eax = guest addr) -> eax s16 ; jwr16(eax = addr, dx = value)
jrd16:
	xorl $2, %eax
	andl $RDMASK, %eax
	movswl rdram(%eax), %eax
	ret
jwr16:
	xorl $2, %eax
	andl $RDMASK, %eax
	movw %dx, rdram(%eax)
	ret
jrd32:
	andl $RDMASK & ~3, %eax
	movl rdram(%eax), %eax
	ret

# jpeg_task -- the OSTask in DMEM 0xFC0 has type 4
	.globl jpeg_task
jpeg_task:
	pushl %ebx
	pushl %esi
	pushl %edi
	pushl %ebp
	movl spmem+0xFD0, %esi		# ucode
	andl $RDMASK, %esi
	movl spmem+0xFD4, %ecx		# ucode_size
	cmpl $0xF80, %ecx
	jbe 1f
	movl $0xF80, %ecx
1:	shrl $1, %ecx			# bytes summed (order-free in a word-native image)
	xorl %eax, %eax
	xorl %edx, %edx
	jecxz 3f
2:	movb rdram(%esi), %dl
	addl %edx, %eax
	incl %esi
	andl $RDMASK, %esi
	decl %ecx
	jnz 2b
3:	cmpl $SUM_PS, %eax
	jne 9f
	testl $1, spmem+0xFC4		# yielding task: not supported
	jnz 9f
	movl spmem+0xFF0, %ebx		# data_ptr -> {addr, count, mode, qY, qU, qV}
	movl %ebx, %eax
	call jrd32
	movl %eax, jaddr
	leal 4(%ebx), %eax
	call jrd32
	movl %eax, jcount
	leal 8(%ebx), %eax
	call jrd32
	movl %eax, jmode
	testl %eax, %eax
	je 4f
	cmpl $2, %eax
	jne 9f
4:	addl $4, %eax
	movl %eax, jsbn
	xorl %ebp, %ebp			# load the three tables
5:	leal 12(%ebx,%ebp,4), %eax
	call jrd32
	movl %eax, %esi
	movl %ebp, %edi
	shll $7, %edi
	addl $jq, %edi
	movl $64, %ecx
6:	movl %esi, %eax
	call jrd16
	movw %ax, (%edi)
	addl $2, %esi
	addl $2, %edi
	decl %ecx
	jnz 6b
	incl %ebp
	cmpl $3, %ebp
	jb 5b
	fldcw fpu_cw_trunc
7:	cmpl $0, jcount
	je 8f
	call j_macroblock
	decl jcount
	movl jsbn, %eax			# address += 2 * 64 * subblocks
	shll $7, %eax
	addl %eax, jaddr
	jmp 7b
8:	fldcw fpu_cw
9:	popl %ebp
	popl %edi
	popl %esi
	popl %ebx
	ret

# j_macroblock -- decode the macroblock at jaddr in place
j_macroblock:
	movl jsbn, %ecx			# load 64 * subblocks halfwords
	shll $6, %ecx
	movl jaddr, %esi
	movl $jmb, %edi
1:	movl %esi, %eax
	call jrd16
	movw %ax, (%edi)
	addl $2, %esi
	addl $2, %edi
	decl %ecx
	jnz 1b
	xorl %ebx, %ebx			# subblock
	xorl %ebp, %ebp			# table index q
2:	movl jsbn, %eax			# chroma: the last two subblocks
	subl %ebx, %eax
	cmpl $2, %eax
	ja 3f
	incl %ebp
3:	movl %ebx, %edi			# edi = subblock
	shll $7, %edi
	addl $jmb, %edi
	movl %ebp, %esi
	shll $7, %esi
	addl $jq, %esi
	xorl %ecx, %ecx			# dequantise: sat16(c * q) << 4
4:	movswl (%edi,%ecx,2), %eax
	movswl (%esi,%ecx,2), %edx
	imull %edx, %eax
	cmpl $32767, %eax
	jle 5f
	movl $32767, %eax
5:	cmpl $-32768, %eax
	jge 6f
	movl $-32768, %eax
6:	shll $4, %eax
	movw %ax, (%edi,%ecx,2)
	incl %ecx
	cmpl $64, %ecx
	jb 4b
	xorl %ecx, %ecx			# zig-zag into jtmp
7:	movzbl j_zz(%ecx), %eax
	movw (%edi,%eax,2), %ax
	movw %ax, jtmp(,%ecx,2)
	incl %ecx
	cmpl $64, %ecx
	jb 7b
	call j_idct			# jtmp -> (%edi)
	incl %ebx
	cmpl jsbn, %ebx
	jb 2b
	cmpl $0, jmode
	jne 20f
	# mode 0: 8 lines of 16 pixels; Y0|Y1 rows, U/V rows
	xorl %ebx, %ebx
	movl jaddr, %ebp
10:	movl %ebx, %esi
	shll $4, %esi
	leal jmb(%esi), %esi		# y row
	movl %ebx, %edi
	shll $4, %edi
	leal jmb+2*128(%edi), %edi	# u row (u_offset = 128 + 8i)
	call j_line
	addl $32, %ebp
	incl %ebx
	cmpl $8, %ebx
	jb 10b
	ret
	# mode 2: 16 lines; rows 0-7 from Y0|Y1, 8-15 from Y2|Y3, chroma 4:2:0
20:	xorl %ebx, %ebx
	movl jaddr, %ebp
21:	movl %ebx, %esi			# y_offset = 16i (+64 from i = 4 on)
	shll $5, %esi
	cmpl $4, %ebx
	jb 22f
	addl $2*64, %esi
22:	addl $jmb, %esi
	movl %ebx, %edi
	shll $4, %edi
	leal jmb+2*256(%edi), %edi	# u_offset = 256 + 8i
	call j_line
	addl $16, %esi
	addl $32, %ebp
	call j_line
	addl $32, %ebp
	incl %ebx
	cmpl $8, %ebx
	jb 21b
	ret

# j_line -- esi = 8 Y (+64: next 8 Y), edi = 8 U (+64: V), ebp = guest addr
j_line:
	pushl %ebx
	xorl %ebx, %ebx
1:	movl %ebx, %eax			# pixel x: y = x < 8 ? y[x] : y[64 + x - 8]
	cmpl $8, %eax
	jb 2f
	addl $56, %eax
2:	filds (%esi,%eax,2)
	fadds j_2048			# fY
	movl %ebx, %eax
	shrl $1, %eax			# u[x/2], v[x/2]
	filds 128(%edi,%eax,2)		# fV
	filds (%edi,%eax,2)		# fU fV fY
	# r = fY + 1.4025 fV
	fld %st(1)
	fmull j_rv
	fadd %st(3), %st
	fistpl jt
	# g = fY - 0.3443 fU - 0.7144 fV
	fld %st(0)
	fmull j_gu
	fld %st(2)
	fmull j_gv
	faddp
	fadd %st(3), %st
	fistpl jt+4
	# b = fY + 1.7729 fU
	fmull j_bu
	faddp %st, %st(2)		# fV, fY+b
	fstp %st(0)
	fistpl jt+8
	movl jt, %eax
	call j_clamp
	movl %eax, %edx
	shll $4, %edx			# r << 4
	movl jt+4, %eax
	call j_clamp
	shrl $1, %eax
	orl %eax, %edx
	movl jt+8, %eax
	call j_clamp
	shrl $6, %eax
	orl %eax, %edx
	orl $1, %edx
	leal (%ebp,%ebx,2), %eax
	call jwr16
	incl %ebx
	cmpl $16, %ebx
	jb 1b
	popl %ebx
	ret

# j_clamp -- eax (as int16) clamped to [0, 0xff0], & 0xf80
j_clamp:
	movswl %ax, %eax
	cmpl $0xFF0, %eax
	jle 1f
	movl $0xFF0, %eax
1:	testl %eax, %eax
	jns 2f
	xorl %eax, %eax
2:	andl $0xF80, %eax
	ret

# j_idct -- 8x8 inverse DCT of jtmp (s16) into (%edi) (s16, >> 3)
j_idct:
	pushl %ebx
	pushl %esi
	xorl %ebx, %ebx			# rows: jx = row i, out = jblk[i], stride 32
1:	xorl %ecx, %ecx
2:	movl %ebx, %eax
	shll $3, %eax
	addl %ecx, %eax
	filds jtmp(,%eax,2)
	fstps jx(,%ecx,4)
	incl %ecx
	cmpl $8, %ecx
	jb 2b
	movl $jx, %esi
	leal jblk(,%ebx,4), %edx
	movl $32, %ecx
	call j_idct1d
	incl %ebx
	cmpl $8, %ebx
	jb 1b
	xorl %ebx, %ebx			# columns: in = jblk row i, out = jx
3:	movl %ebx, %esi
	shll $5, %esi
	addl $jblk, %esi
	movl $jx, %edx
	movl $4, %ecx
	call j_idct1d
	xorl %ecx, %ecx			# dst[i + 8j] = (s16)x[j] >> 3
4:	flds jx(,%ecx,4)
	fistpl jt
	movswl jt, %eax
	sarl $3, %eax
	movl %ecx, %edx
	shll $3, %edx
	addl %ebx, %edx
	movw %ax, (%edi,%edx,2)
	incl %ecx
	cmpl $8, %ecx
	jb 4b
	incl %ebx
	cmpl $8, %ebx
	jb 3b
	popl %esi
	popl %ebx
	ret

# j_idct1d -- esi = 8 floats in, edx = out, ecx = out stride (bytes)
	.set X15, jt+16
	.set X37, jt+20
	.set X17, jt+24
	.set X35, jt+28
	.set X1357, jt+32
	.set X26, jt+36
	.set F0, jt+40
	.set F1, jt+44
	.set F2, jt+48
	.set F3, jt+52
	.macro SUM2 a, b, k, dst
	flds \a(%esi)
	fadds \b(%esi)
	fmuls \k
	fstps \dst
	.endm
	.macro EVEN dst, xi, k		# dst = X1357 + xa + K * x[i] + xb (st0 = xa + xb)
	flds \xi(%esi)
	fmuls \k
	faddp
	fadds X1357
	fstps \dst
	.endm
	.macro OUT
	fstps (%edx)
	addl %ecx, %edx
	.endm
j_idct1d:
	SUM2 4, 20, j_k+8, X15
	SUM2 12, 28, j_k+12, X37
	SUM2 4, 28, j_k+32, X17
	SUM2 12, 20, j_k+36, X35
	flds 4(%esi)
	fadds 12(%esi)
	fadds 20(%esi)
	fadds 28(%esi)
	fmuls j_c3
	fstps X1357
	SUM2 8, 24, j_c6, X26
	flds 0(%esi)
	fadds 16(%esi)
	fstps F0
	flds 0(%esi)
	fsubs 16(%esi)
	fstps F1
	flds 8(%esi)
	fmuls j_k
	fadds X26
	fstps F2
	flds 24(%esi)
	fmuls j_k+4
	fadds X26
	fstps F3
	# e0..e3 into jt+0..12
	flds X15
	fadds X17
	EVEN jt+0, 4, j_k+16
	flds X37
	fadds X35
	EVEN jt+4, 12, j_k+24
	flds X15
	fadds X35
	EVEN jt+8, 20, j_k+20
	flds X37
	fadds X17
	EVEN jt+12, 28, j_k+28
	flds F0				# 0: f0 + f2 + e0
	fadds F2
	fadds jt+0
	OUT
	flds F1				# 1: f1 + f3 + e1
	fadds F3
	fadds jt+4
	OUT
	flds F1				# 2: f1 - f3 + e2
	fsubs F3
	fadds jt+8
	OUT
	flds F0				# 3: f0 - f2 + e3
	fsubs F2
	fadds jt+12
	OUT
	flds F0				# 4: f0 - f2 - e3
	fsubs F2
	fsubs jt+12
	OUT
	flds F1				# 5: f1 - f3 - e2
	fsubs F3
	fsubs jt+8
	OUT
	flds F1				# 6: f1 + f3 - e1
	fadds F3
	fsubs jt+4
	OUT
	flds F0				# 7: f0 + f2 - e0
	fadds F2
	fsubs jt+0
	OUT
	ret
