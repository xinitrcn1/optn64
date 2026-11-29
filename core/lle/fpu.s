# optn64 LLE core: COP1 (FPU), COP2 and COP3.
#
# Arithmetic runs on the x87 with a 53-bit significand and the guest's
# rounding mode; single-precision results are rounded once more on the
# store, which is exact for + - * / sqrt because 53 >= 2*24 + 2 (S. A.
# Figueroa, "When is double rounding innocuous?", ACM SIGNUM Newsletter
# 30(3), 1995).  Exception flags come from the x87 status word and are
# mapped onto FCSR Cause/Flags; enabled causes and Unimplemented Operation
# (E) raise the Floating-Point exception and leave fd unchanged.
#
# FCSR: RM 1:0, Flags 6:2, Enables 11:7, Cause 17:12 (I U O Z V E),
# C 23, FS 24.

	.include "defs.inc"
	.include "lle.inc"

	.set F_I, 0x01			# cause/flag/enable bits (shifted per field)
	.set F_U, 0x02
	.set F_O, 0x04
	.set F_Z, 0x08
	.set F_V, 0x10
	.set F_E, 0x20

	.bss
	.balign 8
ft_a:	.space 8			# operand / result scratch
ft_b:	.space 8
ft_r:	.space 8
f_cause:	.space 4
	.globl c2_latch
c2_latch:	.space 8
	.text

# ------------------------------------------------------------------ registers

# fs32/fs64(eax = register number) -> eax = host address of its 32/64-bit view
fs32:	testl $ST_FR, cop0+C0_STATUS*4
	jz 1f
	leal fpr(,%eax,8), %eax
	ret
1:	movl %eax, %edx			# FR=0: odd registers are the upper halves
	andl $1, %edx
	andl $~1, %eax
	leal fpr(,%eax,8), %eax
	leal (%eax,%edx,4), %eax
	ret
fs64:	testl $ST_FR, cop0+C0_STATUS*4
	jnz 1f
	andl $~1, %eax
1:	leal fpr(,%eax,8), %eax
	ret

	.globl fpu_mode
fpu_mode:
	ret

cu1:	testl $ST_CU1, cop0+C0_STATUS*4
	jz 1f
	ret
1:	movl $1, %eax
	jmp exc_cpu

	.macro FIELD_FS r
	movl %ebx, \r
	shrl $11, \r
	andl $31, \r
	.endm
	.macro FIELD_FT r
	movl %ebx, \r
	shrl $16, \r
	andl $31, \r
	.endm
	.macro FIELD_FD r
	movl %ebx, \r
	shrl $6, \r
	andl $31, \r
	.endm

# ------------------------------------------------------------------ dispatch

	.globl op_cop1
op_cop1:
	call cu1
	F_RS %eax
	cmpl $16, %eax
	jae fp_arith
	jmp *c1_rs(,%eax,4)
	.section .rodata
	.balign 4
c1_rs:	.long c_mfc1, c_dmfc1, c_cfc1, c1_unimp, c_mtc1, c_dmtc1, c_ctc1, c1_unimp
	.long c_bc1, c1_unimp, c1_unimp, c1_unimp, c1_unimp, c1_unimp, c1_unimp, c1_unimp
	.text

c_mfc1:	FIELD_FS %eax
	call fs32
	movl (%eax), %eax
	F_RT %ecx
	SETG32 %ecx
	ret
c_dmfc1:
	FIELD_FS %eax
	call fs64
	movl 4(%eax), %edx
	movl (%eax), %eax
	F_RT %ecx
	SETG %ecx
	ret
c_mtc1:	F_RT %ecx
	movl gpr(,%ecx,8), %ecx
	FIELD_FS %eax
	call fs32
	movl %ecx, (%eax)
	ret
c_dmtc1:
	F_RT %ecx
	FIELD_FS %eax
	call fs64
	movl gpr(,%ecx,8), %edx
	movl %edx, (%eax)
	movl gpr+4(,%ecx,8), %edx
	movl %edx, 4(%eax)
	ret
c_cfc1:	FIELD_FS %eax
	xorl %edx, %edx
	cmpl $0, %eax
	jne 1f
	movl fcr0, %edx
1:	cmpl $31, %eax
	jne 2f
	movl fcr31, %edx
2:	movl %edx, %eax
	F_RT %ecx
	SETG32 %ecx
	ret
c_ctc1:	FIELD_FS %eax
	cmpl $31, %eax
	jne 9f
	F_RT %ecx
	movl gpr(,%ecx,8), %eax
	andl $0x0183FFFF, %eax
	movl %eax, fcr31
	call fpu_rm
	movl fcr31, %eax		# a cause that is enabled (or E) traps now
	movl %eax, %edx
	shrl $12, %eax
	shrl $7, %edx
	orl $F_E, %edx
	andl %edx, %eax
	testl $0x3F, %eax
	jnz 1f
9:	ret
1:	# The trap is taken with the next instruction already decoded: Cause.CE
	# is its coprocessor if it is a COPz instruction, else 0 (n64-systemtest
	# "Fire exception through CTC1 (followed by MFC1/MFC2)").
	xorl %ecx, %ecx
	movl pc, %eax
	cmpl $-1, pc_hi
	jne 2f
	cmpl $0x80000000, %eax
	jb 2f
	cmpl $0xC0000000, %eax
	jae 2f
	andl $0x1FFFFFFC, %eax
	call rd32
	shrl $26, %eax
	movl %eax, %edx
	andl $0x3C, %edx
	cmpl $0x10, %edx
	jne 2f
	andl $3, %eax
	shll $28, %eax
	movl %eax, %ecx
2:	movl cop0+C0_CAUSE*4, %edx
	andl $~0x30000000, %edx
	orl %ecx, %edx
	movl %edx, cop0+C0_CAUSE*4
	movl $1, exc_keep_ce
	jmp exc_fpe

# fpu_rm -- x87 control word from FCSR.RM (nearest, zero, +inf, -inf)
fpu_rm:	movl fcr31, %eax
	andl $3, %eax
	movl rm_cw(,%eax,4), %eax
	movl %eax, fpu_cw
	fldcw fpu_cw
	ret
	.section .rodata
	.balign 4
rm_cw:	.long 0x027F, 0x0E7F, 0x0A7F, 0x067F
	.text

exc_fpe:
	movl $EXC_FPE, %eax
	jmp exc_raise

c_bc1:	testl $0x001C0000, %ebx		# rt beyond nd/tf: Unimplemented
	jnz c1_unimp
	movl fcr31, %eax		# condition C (bit 23)
	shrl $23, %eax
	andl $1, %eax
	testl $0x10000, %ebx		# tf
	jnz 1f
	xorl $1, %eax
1:	testl $0x20000, %ebx		# nd: likely
	jnz 2f
	testl %eax, %eax
	jnz branch_taken
	movl $1, ds_next
	ret
2:	testl %eax, %eax
	jnz branch_taken
	jmp branch_skip

# ------------------------------------------------------------------ arithmetic
#
# VR4300 rules (n64-systemtest / nemu64-test tests/cop1, measured):
# - a subnormal operand, or a NaN whose top fraction bit is clear (the
#   VR4300 does not support those "signalling" NaNs), is Unimplemented (E);
# - a NaN with the top fraction bit set gives Invalid (V) and the default
#   NaN 0x7FBFFFFF / 0x7FF7FFFF_FFFFFFFF;
# - a tiny result is Unimplemented unless FS is set; with FS it flushes to
#   zero or the smallest normal (by rounding direction) and sets U and I,
#   but is Unimplemented again if U or I is enabled;
# - E always traps and is then the only cause; enabled causes trap; else
#   Flags accumulate.  Traps leave fd unchanged.
# - single results (and words) zero the upper half of the register.

	.bss
	.balign 8
fa:	.space 8			# operand fs (raw bits)
fb:	.space 8			# operand ft
fmt:	.space 4			# 0 S, 1 D, 2 W, 3 L
rfmt:	.space 4			# result format
	.text

fp_arith:
	movl $0, fc_extra
	call fpu_rm
	movl $0, f_cause
	F_RS %edx
	subl $16, %edx
	cmpl $5, %edx
	ja f_unimp			# reserved formats
	movl fmt_of(,%edx,4), %eax
	cmpl $-1, %eax
	je f_unimp
	movl %eax, fmt
	movl %eax, rfmt
	call fp_cost
	movl %ebx, %eax			# its fd (not for compares)
	andl $0x30, %eax
	cmpl $0x30, %eax
	je 1f
	movl %ebx, %eax
	shrl $6, %eax
	andl $31, %eax
	incl %eax
	movl %eax, fp_dest
1:
	movl %ebx, %eax
	andl $63, %eax
	cmpl $2, fmt
	jae fa_int
	jmp *fa_tab(,%eax,4)
	.section .rodata
	.balign 4
fmt_of:	.long 0, 1, -1, -1, 2, 3
fa_tab:	.long f_add, f_sub, f_mul, f_div, f_sqrt, f_abs, f_mov, f_neg	# 0
	.long f_roundl, f_truncl, f_ceill, f_floorl, f_roundw, f_truncw, f_ceilw, f_floorw # 8
	.rept 16
	.long f_unimp
	.endr
	.long f_cvts, f_cvtd, f_unimp, f_unimp, f_cvtw, f_cvtl, f_unimp, f_unimp # 32
	.rept 8
	.long f_unimp
	.endr
	.rept 16
	.long f_cmp
	.endr
	.text
fa_int:	cmpl $32, %eax			# W/L sources: only CVT.S / CVT.D
	je f_cvts
	cmpl $33, %eax
	je f_cvtd
	jmp f_unimp

# fp_cost: the FPU blocks the pipeline for the operation's latency, which
# depends on the operands (n64-systemtest "Timing: COP1 instruction"):
# ADD/SUB 3, MUL.S 5 / MUL.D 8, DIV and SQRT .S 29 / .D 58, conversions to
# integers 5, from integers 5; a zero, infinite or NaN operand (and for MUL
# an operand with a zero fraction, for SQRT a negative one, for CVT from an
# integer a zero) shortens it to 2.  MOV/ABS/NEG/C/CVT.D.S take 1.
	.bss
fc_sf:	.space 4			# fs: special
fc_zf:	.space 4			# fs: zero fraction
fc_ng:	.space 4			# fs: negative
fc_st:	.space 4			# ft: special
fc_zt:	.space 4
fc_extra:	.space 4		# extra cycles charged for this operation
fc_bad:		.space 4		# an input is subnormal or NaN
fc_exp:		.space 4		# fs unbiased exponent
	.text
fc_class:				# edx:eax raw, fmt -> ecx: 1 special, 2 zero
	cmpl $1, fmt			# fraction (S/D); ints: 1 when zero
	je 2f
	ja 4f
	movl %eax, %edx			# S
	andl $0x7F800000, %edx
	andl $0x007FFFFF, %eax
	xorl %ecx, %ecx
	testl %eax, %eax
	jnz 1f
	orl $2, %ecx
	testl %edx, %edx
	jz 6f
1:	cmpl $0x7F800000, %edx
	je 6f
	ret
2:	movl %edx, %ecx			# D
	andl $0x7FF00000, %ecx
	andl $0x000FFFFF, %edx
	orl %eax, %edx			# edx = fraction != 0
	pushl %ecx
	xorl %ecx, %ecx
	testl %edx, %edx
	jnz 3f
	orl $2, %ecx
	cmpl $0, (%esp)
	je 5f
3:	cmpl $0x7FF00000, (%esp)
	je 5f
	addl $4, %esp
	ret
5:	addl $4, %esp
6:	orl $1, %ecx
	ret
4:	xorl %ecx, %ecx			# W / L: zero
	cmpl $2, fmt
	jne 7f
	xorl %edx, %edx
7:	orl %edx, %eax
	jnz 8f
	movl $1, %ecx
8:	ret
fc_bad_exp:				# edx:eax raw (S/D) -> ecx = exponent;
	cmpl $1, fmt			# fc_bad |= subnormal or NaN
	je 2f
	movl %eax, %ecx
	shrl $23, %ecx
	andl $0xFF, %ecx
	andl $0x007FFFFF, %eax
	cmpl $0xFF, %ecx
	je 4f
	testl %ecx, %ecx
	jnz 5f
	jmp 3f
2:	movl %edx, %ecx
	shrl $20, %ecx
	andl $0x7FF, %ecx
	andl $0x000FFFFF, %edx
	orl %edx, %eax
	cmpl $0x7FF, %ecx
	je 4f
	testl %ecx, %ecx
	jnz 6f
3:	testl %eax, %eax		# exponent 0: subnormal unless zero
	jz 7f
	movl $1, fc_bad
	jmp 7f
4:	testl %eax, %eax		# max exponent: NaN unless infinite
	jz 8f
	movl $1, fc_bad
8:	movl $1024, %ecx
	ret
5:	subl $127, %ecx
	ret
6:	subl $1023, %ecx
	ret
7:	movl $-1024, %ecx
	ret
fc_load:				# eax = register field -> edx:eax raw
	testl $ST_FR, cop0+C0_STATUS*4
	jnz 1f
	andl $~1, %eax
1:	movl fpr+4(,%eax,8), %edx
	movl fpr(,%eax,8), %eax
	ret
fp_cost:
	pushl %esi
	movl $0, fc_bad
	movl $0, fc_exp
	cmpl $2, fmt
	jae 9f
	FIELD_FS %eax
	call fc_load
	call fc_bad_exp
	movl %ecx, fc_exp
	FIELD_FT %eax
	call fc_load
	call fc_bad_exp
9:
	FIELD_FS %eax
	call fc_load
	movl %edx, fc_ng
	call fc_class
	movl %ecx, %eax
	andl $1, %eax
	movl %eax, fc_sf
	shrl $1, %ecx
	movl %ecx, fc_zf
	FIELD_FT %eax
	call fc_load
	call fc_class
	movl %ecx, %eax
	andl $1, %eax
	movl %eax, fc_st
	shrl $1, %ecx
	movl %ecx, fc_zt
	cmpl $0, fmt			# S: the sign is bit 31 of the low word
	jne 1f
	FIELD_FS %eax
	call fc_load
	movl %eax, fc_ng
1:	movl %ebx, %eax
	andl $63, %eax
	xorl %esi, %esi			# esi = extra cycles
	cmpl $2, fmt			# W/L formats other than CVT.S/CVT.D are
	jb 2f				# unimplemented: one cycle for the real
	cmpl $32, %eax			# operations (0..15, CVT.W, CVT.L), none
	je 2f				# for reserved functions
	cmpl $33, %eax
	je 2f
	cmpl $16, %eax
	jb 3f
	cmpl $36, %eax
	je 3f
	cmpl $37, %eax
	jne .Lfc_done
3:	movl $1, %esi
	jmp .Lfc_done
2:
	movl fc_sf, %edx
	orl fc_st, %edx			# edx = either operand special
	cmpl $1, %eax
	jbe .Lfc_add
	cmpl $2, %eax
	je .Lfc_mul
	cmpl $3, %eax
	je .Lfc_div
	cmpl $4, %eax
	je .Lfc_sqrt
	cmpl $8, %eax
	jb .Lfc_done
	cmpl $16, %eax
	jb .Lfc_int
	cmpl $32, %eax
	je .Lfc_cvts
	cmpl $33, %eax
	je .Lfc_cvtd
	cmpl $36, %eax
	je .Lfc_int
	cmpl $37, %eax
	je .Lfc_int
	jmp .Lfc_done
.Lfc_add:
	movl $2, %esi
	jmp .Lfc_short
.Lfc_mul:
	movl $4, %esi
	cmpl $1, fmt
	jne 1f
	movl $7, %esi
1:	orl fc_zf, %edx
	orl fc_zt, %edx
	jmp .Lfc_short
.Lfc_div:
	movl $28, %esi
	cmpl $1, fmt
	jne .Lfc_short
	movl $57, %esi
	jmp .Lfc_short
.Lfc_sqrt:
	movl fc_sf, %edx
	movl fc_ng, %ecx
	shrl $31, %ecx
	orl %ecx, %edx
	jmp .Lfc_div
.Lfc_int:
	movl $4, %esi
	jmp .Lfc_done
.Lfc_cvts:
	cmpl $1, fmt			# from D: 2
	jne .Lfc_fromint
	movl $1, %esi
	jmp .Lfc_done
.Lfc_cvtd:
	cmpl $0, fmt			# from S: 1
	je .Lfc_done
.Lfc_fromint:
	cmpl $2, fmt
	jb .Lfc_done
	movl $4, %esi
	movl fc_sf, %edx		# (an integer source: 1 when zero)
.Lfc_short:
	testl %edx, %edx
	jz .Lfc_done
	movl $1, %esi
.Lfc_done:
	movl %esi, fc_extra
	addl %esi, cyc_lo
	adcl $0, cyc_hi
	popl %esi
	ret

	.globl c1_unimp
c1_unimp:				# reserved COP1 encodings (rs field)
	movl $0, f_cause
	movl $0, fc_extra
f_unimp:				# Unimplemented Operation: traps, E only
	cmpl $2, fmt			# result-driven traps come after the full
	jae 2f				# latency: underflow, and W conversions of
	cmpl $0, fc_bad			# 2^31 <= |x| < 2^32; input-driven ones
	jne 2f				# after the short one (2)
	movl %ebx, %eax
	andl $63, %eax
	cmpl $4, %eax
	jbe 1f
	cmpl $32, fc_exp
	jge 2f
	cmpl $12, %eax
	jb 2f
	cmpl $15, %eax
	jbe 1f
	cmpl $36, %eax
	je 1f
2:	movl fc_extra, %eax
	decl %eax
	jle 1f
	subl %eax, cyc_lo
	sbbl $0, cyc_hi
1:	movl $0, fc_extra
	movl $F_E, f_cause
	movl fcr31, %eax
	andl $~0x0003F000, %eax
	orl $F_E << 12, %eax
	movl %eax, fcr31
	fninit
	fldcw fpu_cw
	jmp exc_fpe

# Arithmetic register addressing (n64-systemtest full_vs_half_mode): the
# 64-bit physical registers, except that with FR=0 the fs field ignores
# its lowest bit.  Single/word operands are the low 32 bits.
# ld_raw(eax = physical register number) -> (%edi) = raw operand of fmt
ld_raw:	leal fpr(,%eax,8), %eax
	movl (%eax), %edx
	movl %edx, (%edi)
	movl 4(%eax), %edx
	cmpl $1, fmt
	je 1f
	cmpl $3, fmt
	je 1f
	xorl %edx, %edx
1:	movl %edx, 4(%edi)
	ret
ld_fs:	call fs_phys
	movl $fa, %edi
	jmp ld_raw
ld_ft:	FIELD_FT %eax
	movl $fb, %edi
	jmp ld_raw
# fs_phys -> eax = the physical register the fs field selects
fs_phys:
	FIELD_FS %eax
	testl $ST_FR, cop0+C0_STATUS*4
	jnz 1f
	andl $~1, %eax
1:	ret

# classify(esi = raw operand, fmt S/D) -> eax: 0 ordinary (zero, normal,
# infinity), 1 subnormal, 2 NaN with top fraction bit clear, 3 other NaN
classify:
	cmpl $1, fmt
	je 5f
	movl (%esi), %eax
	movl %eax, %edx
	andl $0x7F800000, %edx
	andl $0x007FFFFF, %eax
	jz 9f				# zero or infinity
	testl %edx, %edx
	jz 1f
	cmpl $0x7F800000, %edx
	jne 9f
	testl $0x00400000, %eax
	jz 2f
	jmp 3f
5:	movl 4(%esi), %eax
	movl %eax, %edx
	andl $0x7FF00000, %edx
	andl $0x000FFFFF, %eax
	movl %eax, %ecx
	orl (%esi), %ecx
	jz 9f
	testl %edx, %edx
	jz 1f
	cmpl $0x7FF00000, %edx
	jne 9f
	testl $0x00080000, %eax
	jz 2f
3:	movl $3, %eax
	ret
2:	movl $2, %eax
	ret
1:	movl $1, %eax
	ret
9:	xorl %eax, %eax
	ret

# check_ops(ecx = number of operands 1/2): unsupported operands (subnormal,
# NaN with the top fraction bit clear) are Unimplemented and win; a NaN
# with it set gives Invalid and the default NaN (returns with CF set)
	.bss
co_n:	.space 4
co_a:	.space 4
	.text
check_ops:
	movl %ecx, co_n
	movl $fa, %esi
	call classify
	movl %eax, co_a
	xorl %eax, %eax
	cmpl $2, co_n
	jne 1f
	movl $fb, %esi
	call classify
1:	movl co_a, %edx
	cmpl $1, %eax			# E: either operand of class 1 or 2
	je f_unimp
	cmpl $2, %eax
	je f_unimp
	cmpl $1, %edx
	je f_unimp
	cmpl $2, %edx
	je f_unimp
	cmpl $3, %eax
	je 2f
	cmpl $3, %edx
	je 2f
	clc
	ret
2:	orl $F_V, f_cause		# quiet NaN in: Invalid, default NaN out
	call default_nan
	stc
	ret

default_nan:
	cmpl $1, rfmt
	je 1f
	movl $0x7FBFFFFF, ft_r
	movl $0, ft_r+4
	ret
1:	movl $0xFFFFFFFF, ft_r
	movl $0x7FF7FFFF, ft_r+4
	ret

# x87 loads of the operands in fmt
fld_a:	cmpl $1, fmt
	je 1f
	ja 2f
	flds fa
	ret
1:	fldl fa
	ret
2:	cmpl $3, fmt
	je 3f
	fildl fa
	ret
3:	fildll fa
	ret
fld_b:	cmpl $1, fmt
	je 1f
	flds fb
	ret
1:	fldl fb
	ret

# fin: store st(0) as rfmt into ft_r, derive the causes, apply the tiny and
# NaN rules, then commit and write fd
fin:	cmpl $1, rfmt
	je 1f
	fstps ft_r
	movl $0, ft_r+4
	jmp 2f
1:	fstpl ft_r
2:	fnstsw %ax
	xorl %edx, %edx
	testb $0x01, %al		# IE: invalid -> default NaN
	jz 3f
	orl $F_V, %edx
	pushl %eax
	pushl %edx
	call default_nan
	popl %edx
	popl %eax
3:	testb $0x04, %al
	jz 4f
	orl $F_Z, %edx
4:	testb $0x08, %al
	jz 5f
	orl $F_O, %edx
5:	testb $0x20, %al
	jz 6f
	orl $F_I, %edx
6:	orl %edx, f_cause
	testb $0x10, %al		# UE (tiny and inexact) or a subnormal result
	jnz tiny
	call result_sub
	jnz tiny
	jmp commit

result_sub:				# ZF clear if ft_r is subnormal (rfmt S/D)
	cmpl $1, rfmt
	je 1f
	movl ft_r, %eax
	testl $0x7F800000, %eax
	jnz 8f
	testl $0x007FFFFF, %eax
	ret
1:	movl ft_r+4, %eax
	testl $0x7FF00000, %eax
	jnz 8f
	andl $0x000FFFFF, %eax
	orl ft_r, %eax
	ret
8:	xorl %eax, %eax			# ZF set
	ret

tiny:	testl $0x01000000, fcr31	# FS clear: Unimplemented
	jz f_unimp
	movl fcr31, %eax		# FS with U or I enabled: Unimplemented
	testl $(F_U | F_I) << 7, %eax
	jnz f_unimp
	orl $F_U | F_I, f_cause
	andl $3, %eax			# flush by rounding direction
	movl ft_r, %ecx			# sign
	cmpl $1, rfmt
	jne 1f
	movl ft_r+4, %ecx
1:	andl $0x80000000, %ecx
	xorl %edx, %edx			# 0: zero, 1: smallest normal
	cmpl $2, %eax			# +inf: positive values go up
	jne 2f
	testl %ecx, %ecx
	jnz 3f
	incl %edx
	jmp 3f
2:	cmpl $3, %eax			# -inf: negative values go down
	jne 3f
	testl %ecx, %ecx
	jz 3f
	incl %edx
3:	cmpl $1, rfmt
	je 4f
	shll $23, %edx			# 0x00800000
	orl %ecx, %edx
	movl %edx, ft_r
	jmp commit
4:	shll $20, %edx			# 0x00100000_00000000
	orl %ecx, %edx
	movl %edx, ft_r+4
	movl $0, ft_r
	jmp commit

# commit: Cause = f_cause; enabled causes trap; else Flags |= and write fd
commit:
	movl f_cause, %eax
	movl fcr31, %edx
	andl $~0x0003F000, %edx
	movl %eax, %ecx
	shll $12, %ecx
	orl %ecx, %edx
	movl %edx, fcr31
	shrl $7, %edx
	andl $0x1F, %edx
	testl %edx, %eax
	jz 1f
	fninit
	fldcw fpu_cw
	jmp exc_fpe
1:	andl $0x1F, %eax
	shll $2, %eax
	orl %eax, fcr31
	# write fd (the physical register): S/W zero the upper half
	FIELD_FD %eax
	leal fpr(,%eax,8), %eax
	movl ft_r, %edx
	movl %edx, (%eax)
	movl ft_r+4, %edx
	cmpl $1, rfmt
	je 2f
	cmpl $3, rfmt
	je 2f
	xorl %edx, %edx
2:	movl %edx, 4(%eax)
	ret

	.macro BIN op
	call ld_fs
	call ld_ft
	movl $2, %ecx
	call check_ops
	jc commit
	fnclex
	call fld_a
	call fld_b
	\op
	jmp fin
	.endm
	.macro UN op
	call ld_fs
	movl $1, %ecx
	call check_ops
	jc commit
	fnclex
	call fld_a
	\op
	jmp fin
	.endm

f_add:	BIN faddp
f_sub:	BIN fsubrp			# st1 - st0 (AT&T reverses fsubp)
f_mul:	BIN fmulp
f_div:	BIN fdivrp
f_sqrt:	UN fsqrt
f_abs:	UN fabs
f_neg:	UN fchs
f_mov:	call fs_phys			# raw 64-bit copy, no exceptions
	leal fpr(,%eax,8), %eax
	movl (%eax), %ecx
	movl 4(%eax), %edx
	FIELD_FD %eax
	leal fpr(,%eax,8), %eax
	movl %ecx, (%eax)
	movl %edx, 4(%eax)
	ret

# CVT.S / CVT.D from S, D, W, L
f_cvts:	cmpl $0, fmt
	je f_unimp			# CVT.S.S
	movl $0, %eax
	jmp f_cvt
f_cvtd:	cmpl $1, fmt
	je f_unimp			# CVT.D.D
	movl $1, %eax
f_cvt:	pushl %eax
	call ld_fs
	popl %eax
	movl %eax, rfmt
	cmpl $2, fmt
	jae 1f
	movl $1, %ecx
	call check_ops			# (the default NaN takes rfmt)
	jc commit
	jmp 3f
1:	cmpl $3, fmt			# from L: only [-2^55, 2^55)
	jne 3f
	movl fa+4, %eax
	sarl $23, %eax			# bits 63:55 all equal?
	cmpl $0, %eax
	je 3f
	cmpl $-1, %eax
	jne f_unimp
3:	fnclex
	call fld_a
	jmp fin

# to integer: eax = x87 control word (0: the current mode), ecx = 0 W / 1 L
to_int:	pushl %eax
	pushl %ecx
	call ld_fs
	movl $fa, %esi			# any NaN, infinity or subnormal: E
	call classify
	testl %eax, %eax
	jnz f_unimp
	cmpl $1, fmt
	je 1f
	movl fa, %eax
	andl $0x7F800000, %eax
	cmpl $0x7F800000, %eax
	je f_unimp
	jmp 2f
1:	movl fa+4, %eax
	andl $0x7FF00000, %eax
	cmpl $0x7FF00000, %eax
	je f_unimp
2:	popl %ecx
	popl %eax
	movl %ecx, ti_long
	testl %eax, %eax
	jz 3f
	movl %eax, ti_cw
	fldcw ti_cw
3:	fnclex
	call fld_a
	frndint				# rounded in the chosen direction
	fldcw fpu_cw
	fnstsw %ax			# PE: inexact
	testb $0x20, %al
	jz 4f
	orl $F_I, f_cause
4:	cmpl $0, ti_long
	jne 5f
	fistpll ft_r			# W: [-2^31, 2^31)
	movl ft_r, %eax
	sarl $31, %eax
	cmpl ft_r+4, %eax
	jne f_unimp
	movl $2, rfmt
	movl $0, ft_r+4
	jmp commit
5:	fistpll ft_r			# L: |r| < 2^53
	movl ft_r+4, %eax
	sarl $21, %eax
	cmpl $0, %eax
	je 6f
	cmpl $-1, %eax
	jne f_unimp
	cmpl $0, ft_r			# -2^53 itself is out as well
	jne 6f
	cmpl $0xFFE00000, ft_r+4
	je f_unimp
6:	movl $3, rfmt
	jmp commit
	.bss
ti_cw:	.space 4
ti_long:	.space 4
	.text
	.macro TOINT cw, long
	movl $\cw, %eax
	movl $\long, %ecx
	jmp to_int
	.endm
f_cvtw:	TOINT 0, 0
f_cvtl:	TOINT 0, 1
f_roundw:
	TOINT 0x027F, 0
f_truncw:
	TOINT 0x0E7F, 0
f_ceilw:
	TOINT 0x0A7F, 0
f_floorw:
	TOINT 0x067F, 0
f_roundl:
	TOINT 0x027F, 1
f_truncl:
	TOINT 0x0E7F, 1
f_ceill:
	TOINT 0x0A7F, 1
f_floorl:
	TOINT 0x067F, 1

# C.cond: bit 0 unordered, 1 equal, 2 less, 3 signalling.  A NaN with the
# top fraction bit set is Invalid even for the quiet forms; signalling
# forms raise Invalid for any NaN.  Subnormals compare normally.
f_cmp:	call ld_fs
	call ld_ft
	movl $fa, %esi
	call classify
	movl %eax, %edi
	movl $fb, %esi
	call classify
	xorl %ecx, %ecx			# any NaN / any "quiet" NaN
	cmpl $2, %eax
	jb 1f
	orl $1, %ecx
	cmpl $3, %eax
	jne 1f
	orl $2, %ecx
1:	cmpl $2, %edi
	jb 2f
	orl $1, %ecx
	cmpl $3, %edi
	jne 2f
	orl $2, %ecx
2:	testl $2, %ecx
	jnz 3f
	testl $1, %ecx
	jz 4f
	testl $8, %ebx
	jz 4f
3:	orl $F_V, f_cause
4:	xorl %esi, %esi
	testl $1, %ecx
	jz 5f
	movl $1, %esi			# unordered
	jmp 6f
5:	fnclex
	call fld_b
	call fld_a			# st0 = fs, st1 = ft
	fucomip %st(1), %st
	fstp %st(0)
	sete %dl
	setb %cl
	testb %dl, %dl
	jz 7f
	orl $2, %esi
7:	testb %cl, %cl
	jz 6f
	orl $4, %esi
6:	andl %ebx, %esi
	andl $7, %esi
	movl f_cause, %eax		# Cause; an enabled V traps (C unchanged)
	movl fcr31, %edx
	andl $~0x0003F000, %edx
	movl %eax, %ecx
	shll $12, %ecx
	orl %ecx, %edx
	movl %edx, fcr31
	shrl $7, %edx
	andl $0x1F, %edx
	testl %edx, %eax
	jnz exc_fpe
	shll $2, %eax
	orl %eax, fcr31
	andl $~0x00800000, fcr31
	testl %esi, %esi
	jz 8f
	orl $0x00800000, fcr31
8:	ret

# ------------------------------------------------------------------ FPU loads/stores

	.globl op_lwc1, op_ldc1, op_swc1, op_sdc1
	.bss
fl_ph:	.space 4
fl_mask:	.space 4
	.text
# fea(ecx = mask, edx = ACC_*) -> eax = physical
fea:	movl %ecx, fl_mask
	pushl %edx
	F_RS %eax
	movl gpr(,%eax,8), %esi
	movl gpr+4(,%eax,8), %edi
	F_IMM %eax
	cltd
	addl %esi, %eax
	adcl %edi, %edx
	testl %ecx, %eax
	jnz 1f
	popl %ecx
	call xlat
	movl %eax, fl_ph
	cmpl $3, fl_mask
	jne 2f
	call re_on			# LWC1/SWC1: Reverse Endian word flip
	jz 2f
	xorl $4, fl_ph
	xorl $4, xa_lo
2:	movl fl_ph, %eax
	ret
1:	popl %ecx
	jmp addr_error

op_lwc1:
	call cu1
	movl $3, %ecx
	movl $ACC_LOAD, %edx
	call fea
	call mrd
	movl %eax, %ecx
	F_RT %eax
	call fs32
	movl %ecx, (%eax)
	ret
op_ldc1:
	call cu1
	movl $7, %ecx
	movl $ACC_LOAD, %edx
	call fea
	movl %eax, fl_ph
	call mrd
	pushl %eax
	movl fl_ph, %eax
	addl $4, %eax
	call mrd
	movl %eax, %ecx
	F_RT %eax
	call fs64
	movl %ecx, (%eax)
	popl %ecx
	movl %ecx, 4(%eax)
	ret
op_swc1:
	call cu1
	movl $3, %ecx
	movl $ACC_STORE, %edx
	call fea
	movl %eax, fl_ph
	F_RT %eax
	call fs32
	movl (%eax), %edx
	movl fl_ph, %eax
	movl $-1, %ecx
	jmp mwr
op_sdc1:
	call cu1
	movl $7, %ecx
	movl $ACC_STORE, %edx
	call fea
	movl %eax, fl_ph
	F_RT %eax
	call fs64
	pushl (%eax)
	movl 4(%eax), %edx
	movl fl_ph, %eax
	movl $-1, %ecx
	call mwr
	popl %edx
	movl fl_ph, %eax
	addl $4, %eax
	movl $-1, %ecx
	movl $1, wb_merge		# one write-buffer entry for both words
	jmp mwr

# ------------------------------------------------------------------ COP2 / COP3

# COP2 is absent on the N64 but decoded: Coprocessor Unusable while CU2 is
# clear; otherwise MTC2/DMTC2/CTC2 fill a 64-bit latch that MFC2/CFC2
# (sign-extended) and DMFC2 read, other COP2 operations are Reserved.
	.globl op_cop2, op_cop3, op_lwc2, op_ldc2, op_swc2, op_sdc2
op_cop2:
	testl $ST_CU2, cop0+C0_STATUS*4
	jz cu2_unusable
	F_RS %eax
	cmpl $0, %eax
	je 1f
	cmpl $2, %eax
	je 1f
	cmpl $1, %eax
	je 2f
	cmpl $4, %eax
	je 3f
	cmpl $5, %eax
	je 3f
	cmpl $6, %eax
	je 3f
	movl $2, %eax			# other COP2 operations: RI with CE = 2
	jmp exc_ri_ce
1:	movl c2_latch, %eax
	F_RT %ecx
	SETG32 %ecx
	ret
2:	movl c2_latch, %eax
	movl c2_latch+4, %edx
	F_RT %ecx
	SETG %ecx
	ret
3:	F_RT %ecx
	movl gpr(,%ecx,8), %eax
	movl %eax, c2_latch
	movl gpr+4(,%ecx,8), %eax
	movl %eax, c2_latch+4
	ret
cu2_unusable:
	movl $2, %eax
	jmp exc_cpu
op_lwc2:
op_ldc2:
op_swc2:
op_sdc2:
	testl $ST_CU2, cop0+C0_STATUS*4
	jz cu2_unusable
	jmp exc_ri
op_cop3:
	jmp exc_ri
