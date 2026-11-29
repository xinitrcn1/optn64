# optn64 LLE core: the RSP vector unit (COP2).
#
# 32 vector registers of eight 16-bit lanes (element 0 first; lane n is a
# native u16 at +2n, so big-endian byte b of a register is at +(b ^ 1)),
# a 48-bit accumulator per lane (high/mid/low words), VCO (carry, not
# equal), VCC (compare, clip), VCE, and the divide unit (DIV_IN/DIV_OUT,
# double-precision flag) with the reciprocal / inverse-square-root ROM.
#
# Semantics: n64brew.dev "Reality Signal Processor/CPU Core" (vector
# opcodes, element broadcast, clamping, loads/stores) and n64-systemtest
# tests/rsp (measured; its rcp/rsq reference is followed exactly).  The
# reserved opcodes put vs + vt into the low accumulator and zero vd.

	.include "defs.inc"
	.include "lle.inc"

	.bss
	.balign 16
	.globl vr
vr:		.space 32*16
acc_h:		.space 16		# accumulator words per lane
acc_m:		.space 16
acc_l:		.space 16
vco_c:		.space 8		# per lane: VCO carry, VCO not-equal,
vco_ne:		.space 8		#           VCC compare, VCC clip, VCE
vcc_lo:		.space 8
vcc_hi:		.space 8
vce:		.space 8
div_in:		.space 4
div_out:	.space 4
dp_flag:	.space 4
VS:		.space 32		# operands as s32 (vt with broadcast)
VT:		.space 32
RES:		.space 16		# results (u16)
v_e:		.space 4
v_vs:		.space 4
v_vt:		.space 4
v_vd:		.space 4
	.text

	.section .rodata
	.include "rsptab.inc"
	.text

	.macro LANES lbl		# loop esi = 0..7 (local label 1)
	xorl %esi, %esi
1:
	.endm
	.macro NEXT lbl
	incl %esi
	cmpl $8, %esi
	jb 1b
	.endm

# ------------------------------------------------------------------ COP2 moves

	.globl rsp_cop2, rsp_lwc2, rsp_swc2
rsp_cop2:
	testl $0x02000000, %ebx
	jnz vop
	movl %ebx, %eax
	shrl $21, %eax
	andl $15, %eax
	cmpl $0, %eax
	je c2_mfc2
	cmpl $2, %eax
	je c2_cfc2
	cmpl $4, %eax
	je c2_mtc2
	cmpl $6, %eax
	je c2_ctc2
	ret

# byte b (0..15) of register v: vr + v*16 + (b ^ 1)
	.macro VBYTE v, b, dst		# dst = address
	movl \b, \dst
	andl $15, \dst
	xorl $1, \dst
	shll $4, \v
	leal vr(\v,\dst), \dst
	shrl $4, \v
	.endm

c2_mfc2:				# rt = sext(bytes e, e+1 of vs)
	movl %ebx, %ecx
	shrl $11, %ecx
	andl $31, %ecx			# vs (rd field)
	movl %ebx, %edx
	shrl $7, %edx
	andl $15, %edx			# element (byte)
	VBYTE %ecx, %edx, %eax
	movzbl (%eax), %eax
	shll $8, %eax
	incl %edx
	VBYTE %ecx, %edx, %edi
	movb (%edi), %al
	movswl %ax, %eax
	movl %ebx, %ecx
	shrl $16, %ecx
	andl $31, %ecx
	movl %eax, rsp_gpr(,%ecx,4)
	ret
c2_mtc2:				# bytes e, e+1 of vs = rt (e+1 if < 16)
	movl %ebx, %ecx
	shrl $16, %ecx
	andl $31, %ecx
	movl rsp_gpr(,%ecx,4), %esi	# value
	movl %ebx, %edi
	shrl $11, %edi
	andl $31, %edi
	shll $4, %edi			# vs * 16
	movl %ebx, %ecx
	shrl $7, %ecx
	andl $15, %ecx			# e
	movl %ecx, %eax
	xorl $1, %eax
	movl %esi, %edx
	shrl $8, %edx
	movb %dl, vr(%edi,%eax)
	cmpl $15, %ecx
	je 1f
	incl %ecx
	xorl $1, %ecx
	movl %esi, %edx
	movb %dl, vr(%edi,%ecx)
1:	ret

# flags as 16-bit words: VCO = ne << 8 | carry, VCC = clip << 8 | compare
flags_word:				# esi = high array, edi = low array -> eax
	xorl %eax, %eax
	movl $7, %ecx
1:	shll $1, %eax
	movzbl (%esi,%ecx), %edx
	andl $1, %edx
	shll $8, %edx
	orl %edx, %eax
	movzbl (%edi,%ecx), %edx
	andl $1, %edx
	orl %edx, %eax
	decl %ecx
	jns 1b
	ret
flags_set:				# eax = word -> esi = high array, edi = low
	xorl %ecx, %ecx
1:	movl %eax, %edx
	shrl %cl, %edx
	andl $1, %edx
	movb %dl, (%edi,%ecx)
	movl %eax, %edx
	addl $8, %ecx
	shrl %cl, %edx
	subl $8, %ecx
	andl $1, %edx
	movb %dl, (%esi,%ecx)
	incl %ecx
	cmpl $8, %ecx
	jb 1b
	ret

c2_cfc2:				# rd: 0 VCO, 1 VCC, 2 VCE (others: low 2 bits)
	movl %ebx, %eax
	shrl $11, %eax
	andl $3, %eax
	cmpl $0, %eax
	je 1f
	cmpl $1, %eax
	je 2f
	xorl %eax, %eax			# VCE: 8 bits
	movl $7, %ecx
3:	shll $1, %eax
	movzbl vce(%ecx), %edx
	orl %edx, %eax
	decl %ecx
	jns 3b
	jmp 4f
1:	movl $vco_ne, %esi
	movl $vco_c, %edi
	call flags_word
	movswl %ax, %eax
	jmp 4f
2:	movl $vcc_hi, %esi
	movl $vcc_lo, %edi
	call flags_word
	movswl %ax, %eax
4:	movl %ebx, %ecx
	shrl $16, %ecx
	andl $31, %ecx
	movl %eax, rsp_gpr(,%ecx,4)
	ret
c2_ctc2:
	movl %ebx, %ecx
	shrl $16, %ecx
	andl $31, %ecx
	movl rsp_gpr(,%ecx,4), %eax
	movl %ebx, %ecx
	shrl $11, %ecx
	andl $3, %ecx
	cmpl $0, %ecx
	je 1f
	cmpl $1, %ecx
	je 2f
	xorl %ecx, %ecx			# VCE
3:	movl %eax, %edx
	shrl %cl, %edx
	andl $1, %edx
	movb %dl, vce(%ecx)
	incl %ecx
	cmpl $8, %ecx
	jb 3b
	ret
1:	movl $vco_ne, %esi
	movl $vco_c, %edi
	jmp flags_set
2:	movl $vcc_hi, %esi
	movl $vcc_lo, %edi
	jmp flags_set

# ------------------------------------------------------------------ vector ops

# element broadcast: lane i of vt takes element bsel(e, i)
	.section .rodata
	.balign 4
bsel:	.byte 0,1,2,3,4,5,6,7,  0,1,2,3,4,5,6,7
	.byte 0,0,2,2,4,4,6,6,  1,1,3,3,5,5,7,7
	.byte 0,0,0,0,4,4,4,4,  1,1,1,1,5,5,5,5
	.byte 2,2,2,2,6,6,6,6,  3,3,3,3,7,7,7,7
	.byte 0,0,0,0,0,0,0,0,  1,1,1,1,1,1,1,1
	.byte 2,2,2,2,2,2,2,2,  3,3,3,3,3,3,3,3
	.byte 4,4,4,4,4,4,4,4,  5,5,5,5,5,5,5,5
	.byte 6,6,6,6,6,6,6,6,  7,7,7,7,7,7,7,7
vop_tab:
	.long v_mulf, v_mulu, v_rndp, v_mulq, v_mudl, v_mudm, v_mudn, v_mudh	# 00
	.long v_macf, v_macu, v_rndn, v_macq, v_madl, v_madm, v_madn, v_madh	# 08
	.long v_add, v_sub, v_zero, v_abs, v_addc, v_subc, v_zero, v_zero	# 10
	.long v_zero, v_zero, v_zero, v_zero, v_zero, v_sar, v_zero, v_zero	# 18
	.long v_lt, v_eq, v_ne, v_ge, v_cl, v_ch, v_cr, v_mrg			# 20
	.long v_and, v_nand, v_or, v_nor, v_xor, v_nxor, v_zero, v_zero		# 28
	.long v_rcp, v_rcpl, v_rcph, v_mov, v_rsq, v_rsql, v_rsqh, v_nop	# 30
	.long v_zero, v_zero, v_zero, v_zero, v_zero, v_zero, v_zero, v_nop	# 38
	.text

vop:	pushl %esi
	pushl %edi
	pushl %ebp
	movl %ebx, %eax
	shrl $21, %eax
	andl $15, %eax
	movl %eax, v_e
	movl %ebx, %eax
	shrl $16, %eax
	andl $31, %eax
	movl %eax, v_vt
	movl %ebx, %eax
	shrl $11, %eax
	andl $31, %eax
	movl %eax, v_vs
	movl %ebx, %eax
	shrl $6, %eax
	andl $31, %eax
	movl %eax, v_vd
	movl v_vs, %edx			# VS, VT (broadcast) as s32
	shll $4, %edx
	movl v_vt, %ebp
	shll $4, %ebp
	movl v_e, %ecx
	shll $3, %ecx
	xorl %esi, %esi
1:	movswl vr(%edx,%esi,2), %eax
	movl %eax, VS(,%esi,4)
	movzbl bsel(%ecx,%esi), %edi
	movswl vr(%ebp,%edi,2), %eax
	movl %eax, VT(,%esi,4)
	incl %esi
	cmpl $8, %esi
	jb 1b
	movl %ebx, %eax
	andl $63, %eax
	call *vop_tab(,%eax,4)
	popl %ebp
	popl %edi
	popl %esi
	ret

# store RES into vd
put_res:
	movl v_vd, %edx
	shll $4, %edx
	movl RES, %eax
	movl %eax, vr(%edx)
	movl RES+4, %eax
	movl %eax, vr+4(%edx)
	movl RES+8, %eax
	movl %eax, vr+8(%edx)
	movl RES+12, %eax
	movl %eax, vr+12(%edx)
	ret

# accumulator lane esi <-> edx:eax (48-bit, sign-extended)
acc_get:
	movzwl acc_l(,%esi,2), %eax
	movzwl acc_m(,%esi,2), %edx
	shll $16, %edx
	orl %edx, %eax
	movswl acc_h(,%esi,2), %edx
	ret
acc_set:
	movw %ax, acc_l(,%esi,2)
	shrl $16, %eax
	movw %ax, acc_m(,%esi,2)
	movw %dx, acc_h(,%esi,2)
	ret

# clamps of the accumulator lane esi -> ax
clamp_sm:				# signed bits 47:16
	movzwl acc_m(,%esi,2), %eax
	movswl acc_h(,%esi,2), %edx
	shll $16, %edx
	orl %edx, %eax
sat16:					# eax (s32) -> saturated s16 in ax
	cmpl $32767, %eax
	jle 1f
	movl $32767, %eax
	ret
1:	cmpl $-32768, %eax
	jge 2f
	movl $-32768, %eax
2:	ret
clamp_um:				# unsigned: < 0 -> 0, > 0x7FFF -> 0xFFFF
	movzwl acc_m(,%esi,2), %eax
	movswl acc_h(,%esi,2), %edx
	shll $16, %edx
	orl %edx, %eax
	testl %eax, %eax
	jns 1f
	xorl %eax, %eax
	ret
1:	cmpl $0x7FFF, %eax
	jle 2f
	movl $0xFFFF, %eax
2:	ret
clamp_low:				# low word, saturated by bits 47:16
	movzwl acc_m(,%esi,2), %eax
	movswl acc_h(,%esi,2), %edx
	shll $16, %edx
	orl %edx, %eax
	cmpl $32767, %eax
	jle 1f
	movl $0xFFFF, %eax
	ret
1:	cmpl $-32768, %eax
	jge 2f
	xorl %eax, %eax
	ret
2:	movzwl acc_l(,%esi,2), %eax
	ret

# ---- multiply / accumulate
# product(esi) per kind -> edx:eax (48-bit, to set or add)
	.macro MULOP name, prod, accum, clamp
\name:	pushl %esi
	LANES 1f
	call \prod
	.if \accum
	pushl %eax
	pushl %edx
	call acc_get
	popl %ecx
	addl (%esp), %eax
	adcl %ecx, %edx
	addl $4, %esp
	.endif
	call acc_set
	call \clamp
	movw %ax, RES(,%esi,2)
	NEXT 1b
	popl %esi
	jmp put_res
	.endm

p_frac:					# s * t * 2 + 0x8000
	movl VS(,%esi,4), %eax
	imull VT(,%esi,4), %eax
	cltd
	addl %eax, %eax
	adcl %edx, %edx
	addl $0x8000, %eax
	adcl $0, %edx
	ret
p_frac_nr:				# s * t * 2 (accumulating forms)
	movl VS(,%esi,4), %eax
	imull VT(,%esi,4), %eax
	cltd
	addl %eax, %eax
	adcl %edx, %edx
	ret
p_low:					# (u16 s * u16 t) >> 16
	movzwl VS(,%esi,4), %eax
	movzwl VT(,%esi,4), %ecx
	imull %ecx, %eax
	shrl $16, %eax
	xorl %edx, %edx
	ret
p_mid_m:				# s * u16 t
	movl VS(,%esi,4), %eax
	movzwl VT(,%esi,4), %ecx
	imull %ecx, %eax
	cltd
	ret
p_mid_n:				# u16 s * t
	movzwl VS(,%esi,4), %eax
	imull VT(,%esi,4), %eax
	cltd
	ret
p_high:					# (s * t) << 16
	movl VS(,%esi,4), %eax
	imull VT(,%esi,4), %eax
	movl %eax, %edx
	sarl $16, %edx
	shll $16, %eax
	ret

	MULOP v_mulf, p_frac, 0, clamp_sm
	MULOP v_mulu, p_frac, 0, clamp_um
	MULOP v_mudl, p_low, 0, clamp_low
	MULOP v_mudm, p_mid_m, 0, clamp_sm
	MULOP v_mudn, p_mid_n, 0, clamp_low
	MULOP v_mudh, p_high, 0, clamp_sm
	MULOP v_macf, p_frac_nr, 1, clamp_sm
	MULOP v_macu, p_frac_nr, 1, clamp_um
	MULOP v_madl, p_low, 1, clamp_low
	MULOP v_madm, p_mid_m, 1, clamp_sm
	MULOP v_madn, p_mid_n, 1, clamp_low
	MULOP v_madh, p_high, 1, clamp_sm

# VMULQ: product (+31 if negative) << 16; vd = sat(acc >> 17) & ~15
v_mulq:	pushl %esi
	LANES 1f
	movl VS(,%esi,4), %eax
	imull VT(,%esi,4), %eax
	testl %eax, %eax
	jns 2f
	addl $31, %eax
2:	movl %eax, %edx
	sarl $16, %edx
	shll $16, %eax
	call acc_set
	call q_out
	movw %ax, RES(,%esi,2)
	NEXT 1b
	popl %esi
	jmp put_res
q_out:					# sat(bits 47:16 >> 1) & ~15
	movzwl acc_m(,%esi,2), %eax
	movswl acc_h(,%esi,2), %edx
	shll $16, %edx
	orl %edx, %eax
	sarl $1, %eax
	call sat16
	andl $0xFFF0, %eax
	ret
# VMACQ: nudge bits 47:16 towards zero by 32 unless bit 5 is set
v_macq:	pushl %esi
	LANES 1f
	movzwl acc_m(,%esi,2), %eax
	movswl acc_h(,%esi,2), %edx
	shll $16, %edx
	orl %edx, %eax
	testl $0x20, %eax
	jnz 3f
	testl %eax, %eax
	jns 2f
	addl $32, %eax
	jmp 3f
2:	cmpl $32, %eax
	jl 3f
	subl $32, %eax
3:	movw %ax, acc_m(,%esi,2)
	shrl $16, %eax
	movw %ax, acc_h(,%esi,2)
	call q_out
	movw %ax, RES(,%esi,2)
	NEXT 1b
	popl %esi
	jmp put_res

# VRNDP / VRNDN: add vt (<< 16 if vs is odd) when the accumulator is >= 0 /
# < 0; vd = sat(bits 47:16)
	.macro VRND name, cond
\name:	pushl %esi
	LANES 1f
	call acc_get
	testl %edx, %edx
	\cond 3f
	pushl %eax
	pushl %edx
	movl VT(,%esi,4), %eax
	cltd
	testl $1, v_vs
	jz 2f
	shldl $16, %eax, %edx
	shll $16, %eax
2:	popl %ecx
	addl (%esp), %eax
	adcl %ecx, %edx
	addl $4, %esp
	call acc_set
3:	call clamp_sm
	movw %ax, RES(,%esi,2)
	NEXT 1b
	popl %esi
	jmp put_res
	.endm
	VRND v_rndp, js
	VRND v_rndn, jns

# ---- add / subtract
	.macro FLAGS0			# VCO cleared
	movl $0, vco_c
	movl $0, vco_c+4
	movl $0, vco_ne
	movl $0, vco_ne+4
	.endm
v_add:	pushl %esi
	LANES 1f
	movl VS(,%esi,4), %eax
	addl VT(,%esi,4), %eax
	movzbl vco_c(%esi), %edx
	addl %edx, %eax
	movw %ax, acc_l(,%esi,2)
	call sat16
	movw %ax, RES(,%esi,2)
	NEXT 1b
	popl %esi
	FLAGS0
	jmp put_res
v_sub:	pushl %esi
	LANES 1f
	movl VS(,%esi,4), %eax
	subl VT(,%esi,4), %eax
	movzbl vco_c(%esi), %edx
	subl %edx, %eax
	movw %ax, acc_l(,%esi,2)
	call sat16
	movw %ax, RES(,%esi,2)
	NEXT 1b
	popl %esi
	FLAGS0
	jmp put_res
v_abs:	pushl %esi			# vs < 0: -vt, vs == 0: 0, else vt
	LANES 1f
	movl VT(,%esi,4), %eax
	movl VS(,%esi,4), %edx
	testl %edx, %edx
	jg 3f
	jl 2f
	xorl %eax, %eax
	jmp 3f
2:	negl %eax
	movw %ax, acc_l(,%esi,2)	# (-0x8000 stays 0x8000 in the accumulator)
	call sat16
	jmp 4f
3:	movw %ax, acc_l(,%esi,2)
4:	movw %ax, RES(,%esi,2)
	NEXT 1b
	popl %esi
	jmp put_res
v_addc:	pushl %esi			# unsigned add, carry into VCO
	LANES 1f
	movzwl VS(,%esi,4), %eax
	movzwl VT(,%esi,4), %edx
	addl %edx, %eax
	movw %ax, acc_l(,%esi,2)
	movw %ax, RES(,%esi,2)
	shrl $16, %eax
	movb %al, vco_c(%esi)
	movb $0, vco_ne(%esi)
	NEXT 1b
	popl %esi
	jmp put_res
v_subc:	pushl %esi			# unsigned sub: borrow, not-equal
	LANES 1f
	movzwl VS(,%esi,4), %eax
	movzwl VT(,%esi,4), %edx
	subl %edx, %eax
	movw %ax, acc_l(,%esi,2)
	movw %ax, RES(,%esi,2)
	setnz %dl
	movb %dl, vco_ne(%esi)
	shrl $31, %eax
	movb %al, vco_c(%esi)
	NEXT 1b
	popl %esi
	jmp put_res
v_sar:	movl v_e, %eax			# 8 high, 9 mid, 10 low accumulator
	cmpl $8, %eax
	je 1f
	cmpl $9, %eax
	je 2f
	cmpl $10, %eax
	je 3f
	movl $0, RES
	movl $0, RES+4
	movl $0, RES+8
	movl $0, RES+12
	jmp put_res
1:	movl $acc_h, %esi
	jmp 4f
2:	movl $acc_m, %esi
	jmp 4f
3:	movl $acc_l, %esi
4:	movl (%esi), %eax
	movl %eax, RES
	movl 4(%esi), %eax
	movl %eax, RES+4
	movl 8(%esi), %eax
	movl %eax, RES+8
	movl 12(%esi), %eax
	movl %eax, RES+12
	jmp put_res
v_zero:	pushl %esi			# reserved: acc low = vs + vt, vd = 0
	LANES 1f
	movl VS(,%esi,4), %eax
	addl VT(,%esi,4), %eax
	movw %ax, acc_l(,%esi,2)
	movw $0, RES(,%esi,2)
	NEXT 1b
	popl %esi
	jmp put_res
v_nop:	ret

# ---- compares (VCC compare bit; result = cond ? vs : vt; VCO cleared)
	.macro SELECT name
\name:	pushl %esi
	LANES 1f
	call \name\()_c
	movb %al, vcc_lo(%esi)
	movb $0, vcc_hi(%esi)
	testl %eax, %eax
	movl VT(,%esi,4), %eax
	jz 2f
	movl VS(,%esi,4), %eax
2:	movw %ax, acc_l(,%esi,2)
	movw %ax, RES(,%esi,2)
	NEXT 1b
	popl %esi
	FLAGS0
	jmp put_res
	.endm
v_lt_c:	movl VS(,%esi,4), %edx		# s < t, or equal with ne & carry
	cmpl VT(,%esi,4), %edx
	jl 1f
	jg 0f
	movb vco_ne(%esi), %al
	andb vco_c(%esi), %al
	movzbl %al, %eax
	ret
0:	xorl %eax, %eax
	ret
1:	movl $1, %eax
	ret
v_eq_c:	movl VS(,%esi,4), %edx		# equal and not ne
	cmpl VT(,%esi,4), %edx
	jne 0f
	movzbl vco_ne(%esi), %eax
	xorl $1, %eax
	ret
0:	xorl %eax, %eax
	ret
v_ne_c:	movl VS(,%esi,4), %edx		# not equal, or ne
	cmpl VT(,%esi,4), %edx
	jne 1f
	movzbl vco_ne(%esi), %eax
	ret
1:	movl $1, %eax
	ret
v_ge_c:	movl VS(,%esi,4), %edx		# s > t, or equal unless ne & carry
	cmpl VT(,%esi,4), %edx
	jg 1f
	jl 0f
	movb vco_ne(%esi), %al
	andb vco_c(%esi), %al
	xorb $1, %al
	movzbl %al, %eax
	ret
0:	xorl %eax, %eax
	ret
1:	movl $1, %eax
	ret
	SELECT v_lt
	SELECT v_eq
	SELECT v_ne
	SELECT v_ge
v_mrg:	pushl %esi			# VCC compare ? vs : vt
	LANES 1f
	movl VT(,%esi,4), %eax
	cmpb $0, vcc_lo(%esi)
	je 2f
	movl VS(,%esi,4), %eax
2:	movw %ax, acc_l(,%esi,2)
	movw %ax, RES(,%esi,2)
	NEXT 1b
	popl %esi
	FLAGS0
	jmp put_res

# ---- clip operations
v_ch:	pushl %esi
	LANES 1f
	movl VS(,%esi,4), %eax		# s
	movl VT(,%esi,4), %edx		# t
	movl %eax, %ecx
	xorl %edx, %ecx
	js 2f
	# same signs: d = s - t
	movb $0, vco_c(%esi)
	movb $0, vce(%esi)
	movl %edx, %ecx			# compare bit: t < 0
	shrl $31, %ecx
	movb %cl, vcc_lo(%esi)
	movl %eax, %ecx
	subl %edx, %ecx			# clip bit: s - t >= 0
	setns %cl
	movb %cl, vcc_hi(%esi)
	movl %eax, %ecx
	subl %edx, %ecx
	setnz %cl
	movb %cl, vco_ne(%esi)
	cmpb $0, vcc_hi(%esi)
	je 3f
	movl %edx, %eax			# ge: t, else s
	jmp 3f
2:	# different signs: d = s + t
	movb $1, vco_c(%esi)
	movl %edx, %ecx			# clip bit: t < 0
	shrl $31, %ecx
	movb %cl, vcc_hi(%esi)
	movl %eax, %ecx
	addl %edx, %ecx
	cmpl $-1, %ecx
	sete %cl
	movb %cl, vce(%esi)
	movl %eax, %ecx
	addl %edx, %ecx
	setle %cl			# compare bit: s + t <= 0
	movb %cl, vcc_lo(%esi)
	movl %eax, %ecx			# ne: s + t != 0 and s != ~t
	addl %edx, %ecx
	jz 4f
	movl %edx, %ecx
	notl %ecx
	cmpl %ecx, %eax
	je 4f
	movb $1, vco_ne(%esi)
	jmp 5f
4:	movb $0, vco_ne(%esi)
5:	cmpb $0, vcc_lo(%esi)
	je 3f
	movl %edx, %eax			# le: -t, else s
	negl %eax
3:	movw %ax, acc_l(,%esi,2)
	movw %ax, RES(,%esi,2)
	NEXT 1b
	popl %esi
	jmp put_res
# (in VCH the "ne" of the same-sign case also checks s != ~t, which
#  cannot hold when the signs agree, so s - t != 0 is enough)

v_cl:	pushl %esi
	LANES 1f
	movzwl VS(,%esi,4), %eax	# unsigned s, t
	movzwl VT(,%esi,4), %edx
	cmpb $0, vco_c(%esi)
	je 2f
	# signs differed (VCH): compare bit
	cmpb $0, vco_ne(%esi)
	jne 6f
	movl %eax, %ecx
	addl %edx, %ecx			# 17-bit sum
	movl %ecx, %edi
	andl $0xFFFF, %edi		# sum16
	shrl $16, %ecx			# carry
	cmpb $0, vce(%esi)
	je 3f
	testl %edi, %edi		# VCE: !sum16 || !carry
	jz 4f
	testl %ecx, %ecx
	jz 4f
	jmp 5f
3:	testl %edi, %edi		# !sum16 && !carry
	jnz 5f
	testl %ecx, %ecx
	jnz 5f
4:	movb $1, vcc_lo(%esi)
	jmp 6f
5:	movb $0, vcc_lo(%esi)
6:	cmpb $0, vcc_lo(%esi)
	je 7f
	negl %edx			# -t
	movl %edx, %eax
7:	jmp 9f
2:	# same signs: clip bit
	cmpb $0, vco_ne(%esi)
	jne 8f
	movl %eax, %ecx
	subl %edx, %ecx
	setns %cl
	movb %cl, vcc_hi(%esi)
8:	cmpb $0, vcc_hi(%esi)
	je 9f
	movl %edx, %eax
9:	movw %ax, acc_l(,%esi,2)
	movw %ax, RES(,%esi,2)
	NEXT 1b
	popl %esi
	FLAGS0
	movl $0, vce
	movl $0, vce+4
	jmp put_res

v_cr:	pushl %esi
	LANES 1f
	movl VS(,%esi,4), %eax
	movl VT(,%esi,4), %edx
	movl %eax, %ecx
	xorl %edx, %ecx
	js 2f
	movl %edx, %ecx			# same signs: compare = t < 0
	shrl $31, %ecx
	movb %cl, vcc_lo(%esi)
	movl %eax, %ecx
	subl %edx, %ecx
	setns %cl			# clip = s - t >= 0
	movb %cl, vcc_hi(%esi)
	testb %cl, %cl
	je 3f
	movl %edx, %eax
	jmp 3f
2:	movl %edx, %ecx			# differ: clip = t < 0
	shrl $31, %ecx
	movb %cl, vcc_hi(%esi)
	movl %eax, %ecx
	addl %edx, %ecx
	incl %ecx
	setle %cl			# compare = s + t + 1 <= 0
	movb %cl, vcc_lo(%esi)
	testb %cl, %cl
	je 3f
	movl %edx, %eax
	notl %eax
3:	movw %ax, acc_l(,%esi,2)
	movw %ax, RES(,%esi,2)
	NEXT 1b
	popl %esi
	FLAGS0
	movl $0, vce
	movl $0, vce+4
	jmp put_res

# ---- logic
	.macro LOGICV name, op, inv
\name:	pushl %esi
	LANES 1f
	movl VS(,%esi,4), %eax
	\op VT(,%esi,4), %eax
	.if \inv
	notl %eax
	.endif
	movw %ax, acc_l(,%esi,2)
	movw %ax, RES(,%esi,2)
	NEXT 1b
	popl %esi
	jmp put_res
	.endm
	LOGICV v_and, andl, 0
	LOGICV v_nand, andl, 1
	LOGICV v_or, orl, 0
	LOGICV v_nor, orl, 1
	LOGICV v_xor, xorl, 0
	LOGICV v_nxor, xorl, 1

# ---- divide unit: vd[vs & 7] = result; the low accumulator takes vt
#      (with broadcast); input element vt[e & 7]
div_acc:
	pushl %esi
	LANES 1f
	movl VT(,%esi,4), %eax
	movw %ax, acc_l(,%esi,2)
	NEXT 1b
	popl %esi
	ret
div_elem:				# eax = vt[e & 7] (u16)
	movl v_vt, %eax
	shll $4, %eax
	movl v_e, %ecx
	andl $7, %ecx
	movzwl vr(%eax,%ecx,2), %eax
	ret
div_put:				# vd[vs & 7] = ax
	movl v_vd, %edx
	shll $4, %edx
	movl v_vs, %ecx
	andl $7, %ecx
	movw %ax, vr(%edx,%ecx,2)
	ret

# rcp/rsq(eax = input) -> eax (n64-systemtest's reference algorithm)
rcp32:	movl $0, rq_sq
	jmp rq
rsq32:	movl $1, rq_sq
rq:	testl %eax, %eax
	jnz 1f
	movl $0x7FFFFFFF, %eax
	ret
1:	cmpl $0xFFFF8000, %eax
	jne 2f
	movl $0xFFFF0000, %eax
	ret
2:	jbe 3f				# above 0xFFFF8000: one less
	decl %eax
3:	movl %eax, rq_neg
	testl %eax, %eax
	jns 4f
	notl %eax
4:	movl %eax, %edx			# shift = clz(pos) + 1
	movl $32, %ecx
	testl %eax, %eax
	jz 5f
	bsrl %eax, %ecx
	xorl $31, %ecx
5:	incl %ecx
	movl %ecx, rq_shift
	shll %cl, %edx			# (x86 masks the count like Rust's wrapping)
	cmpl $0, rq_sq
	jne 6f
	shrl $23, %edx			# rcp index
	movzwl rcp_rom(,%edx,2), %eax
	shll $14, %eax
	orl $0x40000000, %eax
	movl $32, %ecx
	subl rq_shift, %ecx
	shrl %cl, %eax
	jmp 7f
6:	shrl $24, %edx			# rsq index: + 256 for odd shifts
	movl rq_shift, %ecx
	andl $1, %ecx
	shll $8, %ecx
	orl %ecx, %edx
	movzwl rsq_rom(,%edx,2), %eax
	shll $14, %eax
	orl $0x40000000, %eax
	movl $32, %ecx
	subl rq_shift, %ecx
	shrl $1, %ecx
	shrl %cl, %eax
7:	cmpl $0, rq_neg
	jns 8f
	notl %eax
8:	ret
	.bss
rq_sq:		.space 4
rq_neg:		.space 4
rq_shift:	.space 4
	.text

	.macro DIVOP name, func, low
\name:	call div_acc
	call div_elem
	.if \low
	cmpl $0, dp_flag		# double precision: DIV_IN << 16 | element
	je 1f
	movl div_in, %ecx
	shll $16, %ecx
	orl %ecx, %eax
	jmp 2f
1:
	.endif
	movswl %ax, %eax
2:	call \func
	movl %eax, %ecx
	shrl $16, %ecx
	movl %ecx, div_out
	call div_put
	movl $0, dp_flag
	ret
	.endm
	DIVOP v_rcp, rcp32, 0
	DIVOP v_rcpl, rcp32, 1
	DIVOP v_rsq, rsq32, 0
	DIVOP v_rsql, rsq32, 1
v_rcph:
v_rsqh:	call div_acc			# DIV_IN = element, vd = DIV_OUT
	call div_elem
	movl %eax, div_in
	movl div_out, %eax
	call div_put
	movl $1, dp_flag
	ret
v_mov:	call div_acc			# vd[vs & 7] = vt (broadcast) at that lane
	movl v_vs, %ecx
	andl $7, %ecx
	movl VT(,%ecx,4), %eax
	jmp div_put

# ------------------------------------------------------------------ loads/stores

	.bss
ls_vt:	.space 4
ls_e:	.space 4
ls_addr:	.space 4
tmpv:	.space 16
	.text

# ls_decode(ecx = size shift) -> ls_vt, ls_e, ls_addr = rs + offset << shift
ls_decode:
	movl %ebx, %eax
	shrl $16, %eax
	andl $31, %eax
	movl %eax, ls_vt
	movl %ebx, %eax
	shrl $7, %eax
	andl $15, %eax
	movl %eax, ls_e
	movl %ebx, %eax			# offset: 7-bit signed
	shll $25, %eax
	sarl $25, %eax
	shll %cl, %eax
	movl %ebx, %edx
	shrl $21, %edx
	andl $31, %edx
	addl rsp_gpr(,%edx,4), %eax
	movl %eax, ls_addr
	ret

# vb_addr(eax = byte index) -> eax = address of byte (index & 15) of ls_vt
vb_addr:
	andl $15, %eax
	xorl $1, %eax
	movl ls_vt, %edx
	shll $4, %edx
	leal vr(%edx,%eax), %eax
	ret
# vel_addr(eax = element index) -> eax = address of element (& 7) of ls_vt
vel_addr:
	andl $7, %eax
	movl ls_vt, %edx
	shll $4, %edx
	leal vr(%edx,%eax,2), %eax
	ret

rsp_lwc2:
	pushl %esi
	pushl %edi
	pushl %ebp
	movl %ebx, %eax
	shrl $11, %eax
	andl $31, %eax
	cmpl $12, %eax
	jae 9f
	call *lwc2_tab(,%eax,4)
9:	popl %ebp
	popl %edi
	popl %esi
	ret
rsp_swc2:
	pushl %esi
	pushl %edi
	pushl %ebp
	movl %ebx, %eax
	shrl $11, %eax
	andl $31, %eax
	cmpl $12, %eax
	jae 9f
	call *swc2_tab(,%eax,4)
9:	popl %ebp
	popl %edi
	popl %esi
	ret
	.section .rodata
	.balign 4
lwc2_tab: .long l_bv, l_sv, l_lv, l_dv, l_qv, l_rv, l_pv, l_uv, l_hv, l_fv, l_wv, l_tv
swc2_tab: .long s_bv, s_sv, s_lv, s_dv, s_qv, s_rv, s_pv, s_uv, s_hv, s_fv, s_wv, s_tv
	.text

# LBV/LSV/LLV/LDV: n bytes into vt bytes e.. (stopping at byte 15)
	.macro LNV name, shift, n
\name:	movl $\shift, %ecx
	call ls_decode
	xorl %esi, %esi
1:	movl ls_e, %eax
	addl %esi, %eax
	cmpl $16, %eax
	jae 2f
	call vb_addr
	movl %eax, %edi
	movl ls_addr, %eax
	addl %esi, %eax
	call dmem_r8
	movb %al, (%edi)
	incl %esi
	cmpl $\n, %esi
	jb 1b
2:	ret
	.endm
	LNV l_bv, 0, 1
	LNV l_sv, 1, 2
	LNV l_lv, 2, 4
	LNV l_dv, 3, 8

# SBV/SSV/SLV/SDV: vt bytes (e + i) & 15 to n bytes of DMEM
	.macro SNV name, shift, n
\name:	movl $\shift, %ecx
	call ls_decode
	xorl %esi, %esi
1:	movl ls_e, %eax
	addl %esi, %eax
	call vb_addr
	movzbl (%eax), %edx
	movl ls_addr, %eax
	addl %esi, %eax
	call dmem_w8
	incl %esi
	cmpl $\n, %esi
	jb 1b
	ret
	.endm
	SNV s_bv, 0, 1
	SNV s_sv, 1, 2
	SNV s_lv, 2, 4
	SNV s_dv, 3, 8

l_qv:	movl $4, %ecx			# up to the end of the 16-byte block
	call ls_decode
	movl ls_e, %esi
	movl ls_addr, %edi
1:	cmpl $16, %esi
	jae 2f
	movl %esi, %eax
	call vb_addr
	movl %eax, %ebp
	movl %edi, %eax
	call dmem_r8
	movb %al, (%ebp)
	incl %esi
	incl %edi
	testl $15, %edi
	jnz 1b
2:	ret
s_qv:	movl $4, %ecx
	call ls_decode
	movl ls_e, %esi
	movl ls_addr, %edi
1:	movl %esi, %eax
	call vb_addr
	movzbl (%eax), %edx
	movl %edi, %eax
	call dmem_w8
	incl %esi
	incl %edi
	testl $15, %edi
	jnz 1b
	ret
l_rv:	movl $4, %ecx			# the bytes before the address, right-aligned
	call ls_decode
	movl ls_addr, %edi
	movl %edi, %esi
	andl $15, %esi
	negl %esi
	addl $16, %esi
	addl ls_e, %esi			# index = 16 - (addr & 15) + e
	andl $~15, %edi
1:	cmpl $16, %esi
	jae 2f
	movl %esi, %eax
	call vb_addr
	movl %eax, %ebp
	movl %edi, %eax
	call dmem_r8
	movb %al, (%ebp)
	incl %esi
	incl %edi
	jmp 1b
2:	ret
s_rv:	movl $4, %ecx
	call ls_decode
	movl ls_addr, %edi
	movl %edi, %ebp
	andl $15, %ebp			# count = addr & 15
	movl ls_e, %esi			# bytes e .. e + count, from base 16 - count
	andl $~15, %edi
	xorl %ecx, %ecx
1:	cmpl %ebp, %ecx
	jae 2f
	pushl %ecx
	movl %esi, %eax
	addl %ecx, %eax
	addl $16, %eax
	subl %ebp, %eax
	call vb_addr
	movzbl (%eax), %edx
	movl %edi, %eax
	popl %ecx
	pushl %ecx
	addl %ecx, %eax
	call dmem_w8
	popl %ecx
	incl %ecx
	jmp 1b
2:	ret

# LPV/LUV/LHV: element n = byte at addr&~7 + ((addr&7) - e + n*step) & 15,
# shifted left 8 (LPV) or 7 (LUV, LHV)
	.macro LPACK name, shift, step, lsh
\name:	movl $\shift, %ecx
	call ls_decode
	movl ls_addr, %edi
	movl %edi, %ebp
	andl $7, %ebp
	subl ls_e, %ebp			# index
	andl $~7, %edi
	xorl %esi, %esi
1:	movl %esi, %eax
	imull $\step, %eax
	addl %ebp, %eax
	andl $15, %eax
	addl %edi, %eax
	call dmem_r8
	shll $\lsh, %eax
	pushl %eax
	movl %esi, %eax
	call vel_addr
	popl %edx
	movw %dx, (%eax)
	incl %esi
	cmpl $8, %esi
	jb 1b
	ret
	.endm
	LPACK l_pv, 3, 1, 8
	LPACK l_uv, 3, 1, 7
	LPACK l_hv, 4, 2, 7

# SPV/SUV: for byte slots e .. e+7: (slot & 15) < 8 picks the packed form
	.macro SPACK name, first_hi
\name:	movl $3, %ecx
	call ls_decode
	movl ls_e, %esi
	xorl %edi, %edi
1:	movl %esi, %eax
	addl %edi, %eax
	movl %eax, %ecx
	andl $15, %ecx
	cmpl $8, %ecx
	.if \first_hi
	jb 2f
	.else
	jae 2f
	.endif
	shll $1, %eax			# byte (slot << 1) & 15
	call vb_addr
	movzbl (%eax), %edx
	jmp 3f
2:	call vel_addr			# element (slot & 7) >> 7
	movzwl (%eax), %edx
	shrl $7, %edx
3:	movl ls_addr, %eax
	addl %edi, %eax
	call dmem_w8
	incl %edi
	cmpl $8, %edi
	jb 1b
	ret
	.endm
	SPACK s_pv, 0
	SPACK s_uv, 1

s_hv:	movl $4, %ecx			# element bytes, shifted right by 7
	call ls_decode
	movl ls_addr, %edi
	movl %edi, %ebp
	andl $7, %ebp
	andl $~7, %edi
	xorl %esi, %esi
1:	movl ls_e, %eax
	leal (%eax,%esi,2), %eax
	call vb_addr
	movzbl (%eax), %edx
	shll $1, %edx
	pushl %edx
	movl ls_e, %eax
	leal 1(%eax,%esi,2), %eax
	call vb_addr
	movzbl (%eax), %eax
	shrl $7, %eax
	popl %edx
	orl %eax, %edx
	leal (%ebp,%esi,2), %eax
	andl $15, %eax
	addl %edi, %eax
	call dmem_w8
	incl %esi
	cmpl $8, %esi
	jb 1b
	ret

l_fv:	movl $4, %ecx			# fourths into a temporary, then bytes
	call ls_decode			# e .. e+7 of it into vt
	movl ls_addr, %edi
	movl %edi, %ebp
	andl $7, %ebp
	subl ls_e, %ebp
	andl $~7, %edi
	xorl %esi, %esi
1:	leal (%ebp,%esi,4), %eax
	andl $15, %eax
	addl %edi, %eax
	call dmem_r8
	shll $7, %eax
	movw %ax, tmpv(,%esi,2)
	leal 8(%ebp,%esi,4), %eax
	andl $15, %eax
	addl %edi, %eax
	call dmem_r8
	shll $7, %eax
	movw %ax, tmpv+8(,%esi,2)
	incl %esi
	cmpl $4, %esi
	jb 1b
	movl ls_e, %esi
	leal 8(%esi), %edi
	cmpl $16, %edi
	jbe 2f
	movl $16, %edi
2:	cmpl %edi, %esi
	jae 3f
	movl %esi, %eax
	xorl $1, %eax
	movb tmpv(%eax), %dl
	movl %esi, %eax
	call vb_addr
	movb %dl, (%eax)
	incl %esi
	jmp 2b
3:	ret

	.section .rodata
	.balign 4
# SFV: for e, the elements written to offsets 0, 4, 8, 12 (-1: write 0)
sfv_tab:
	.byte 0,1,2,3,  6,7,4,5,  -1,-1,-1,-1,  -1,-1,-1,-1
	.byte 1,2,3,0,  7,4,5,6,  -1,-1,-1,-1,  -1,-1,-1,-1
	.byte 4,5,6,7,  -1,-1,-1,-1,  -1,-1,-1,-1,  3,0,1,2
	.byte 5,6,7,4,  -1,-1,-1,-1,  -1,-1,-1,-1,  0,1,2,3
	.text
s_fv:	movl $4, %ecx
	call ls_decode
	movl ls_addr, %edi
	movl %edi, %ebp
	andl $7, %ebp
	andl $~7, %edi
	xorl %esi, %esi
1:	movl ls_e, %eax
	shll $2, %eax
	movsbl sfv_tab(%eax,%esi), %eax
	xorl %edx, %edx
	testl %eax, %eax
	js 2f
	call vel_addr
	movzwl (%eax), %edx
	shrl $7, %edx
2:	leal (%ebp,%esi,4), %eax
	andl $15, %eax
	addl %edi, %eax
	call dmem_w8
	incl %esi
	cmpl $4, %esi
	jb 1b
	ret

l_wv:	movl $4, %ecx			# bytes 16 - e .. e + 15 (mod 16), one per
	call ls_decode			# consecutive DMEM byte of the block
	movl ls_addr, %edi
	movl $16, %esi
	subl ls_e, %esi
	movl ls_e, %ebp
	addl $16, %ebp
1:	cmpl %ebp, %esi
	jae 2f
	movl %esi, %eax
	call vb_addr
	pushl %eax
	movl %edi, %eax
	call dmem_r8
	popl %edx
	movb %al, (%edx)
	incl %esi
	incl %edi
	jmp 1b
2:	ret
s_wv:	movl $4, %ecx			# bytes e .. e+15 to the block, wrapping
	call ls_decode			# from addr & 7
	movl ls_addr, %edi
	movl %edi, %ebp
	andl $7, %ebp
	andl $~7, %edi
	xorl %esi, %esi
1:	movl ls_e, %eax
	addl %esi, %eax
	call vb_addr
	movzbl (%eax), %edx
	leal (%ebp,%esi), %eax
	andl $15, %eax
	addl %edi, %eax
	call dmem_w8
	incl %esi
	cmpl $16, %esi
	jb 1b
	ret

# LTV/STV: transpose across the 8 registers of vt's group
l_tv:	movl $4, %ecx
	call ls_decode
	movl ls_addr, %edi
	movl %edi, %ebp
	andl $~7, %ebp			# begin
	movl ls_e, %eax
	movl %edi, %ecx
	andl $8, %ecx
	addl %ecx, %eax
	andl $15, %eax
	leal (%ebp,%eax), %edi		# address
	movl ls_vt, %eax
	andl $~7, %eax
	movl %eax, lt_base
	movl ls_e, %eax
	shrl $1, %eax
	movl %eax, lt_off
	xorl %esi, %esi
1:	movl lt_off, %eax		# register base + off
	addl lt_base, %eax
	shll $4, %eax
	movl %eax, lt_reg
	leal (%esi,%esi), %ecx		# byte 2i
	call lt_byte
	leal 1(%esi,%esi), %ecx		# byte 2i+1
	call lt_byte
	movl lt_off, %eax
	incl %eax
	andl $7, %eax
	movl %eax, lt_off
	incl %esi
	cmpl $8, %esi
	jb 1b
	ret
lt_byte:				# reg lt_reg byte ecx = dmem[edi++]
	movl %edi, %eax
	call dmem_r8
	xorl $1, %ecx
	addl lt_reg, %ecx
	movb %al, vr(%ecx)
	incl %edi
	leal 16(%ebp), %eax
	cmpl %eax, %edi
	jne 1f
	movl %ebp, %edi
1:	ret
	.bss
lt_base:	.space 4
lt_off:		.space 4
lt_reg:		.space 4
	.text
s_tv:	movl $4, %ecx
	call ls_decode
	movl ls_addr, %edi
	movl %edi, %ebp
	andl $7, %ebp
	movl ls_e, %eax
	andl $~1, %eax
	subl %eax, %ebp			# base = (addr & 7) - (e & ~1)
	andl $~7, %edi
	movl $16, %ecx
	subl %eax, %ecx
	movl %ecx, st_elem		# element = 16 - (e & ~1)
	movl ls_vt, %esi
	andl $~7, %esi
	movl $8, st_n
1:	call st_byte
	call st_byte
	incl %esi
	decl st_n
	jnz 1b
	ret
st_byte:				# dmem[edi + (base++ & 15)] = r[esi].byte(elem++ & 15)
	movl st_elem, %eax
	andl $15, %eax
	xorl $1, %eax
	movl %esi, %edx
	shll $4, %edx
	movzbl vr(%edx,%eax), %edx
	movl %ebp, %eax
	andl $15, %eax
	addl %edi, %eax
	call dmem_w8
	incl %ebp
	incl st_elem
	ret
	.bss
st_elem:	.space 4
st_n:		.space 4
	.text
