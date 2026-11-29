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
c1_rs:	.long c_mfc1, c_dmfc1, c_cfc1, exc_ri, c_mtc1, c_dmtc1, c_ctc1, exc_ri
	.long c_bc1, exc_ri, exc_ri, exc_ri, exc_ri, exc_ri, exc_ri, exc_ri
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
	jnz exc_fpe
9:	ret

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

c_bc1:	movl fcr31, %eax		# condition C (bit 23)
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

# fp_arith: rs = format (16 S, 17 D, 20 W, 21 L), funct = operation
fp_arith:
	call fpu_rm
	movl $0, f_cause
	movl %ebx, %eax
	andl $63, %eax
	F_RS %edx
	cmpl $16, %edx
	je fa_s
	cmpl $17, %edx
	je fa_d
	cmpl $20, %edx
	je fa_w
	cmpl $21, %edx
	je fa_l
	jmp exc_ri

	.section .rodata
	.balign 4
fa_tab:	.long f_add, f_sub, f_mul, f_div, f_sqrt, f_abs, f_mov, f_neg	# 0
	.long f_roundl, f_truncl, f_ceill, f_floorl, f_roundw, f_truncw, f_ceilw, f_floorw # 8
	.long f_unimp, f_unimp, f_unimp, f_unimp, f_unimp, f_unimp, f_unimp, f_unimp # 16
	.long f_unimp, f_unimp, f_unimp, f_unimp, f_unimp, f_unimp, f_unimp, f_unimp # 24
	.long f_cvts, f_cvtd, f_unimp, f_unimp, f_cvtw, f_cvtl, f_unimp, f_unimp # 32
	.long f_unimp, f_unimp, f_unimp, f_unimp, f_unimp, f_unimp, f_unimp, f_unimp # 40
	.rept 16
	.long f_cmp
	.endr
	.text

	.bss
fmt:	.space 4			# 0 S, 1 D, 2 W, 3 L
	.text
fa_s:	movl $0, fmt
	jmp *fa_tab(,%eax,4)
fa_d:	movl $1, fmt
	jmp *fa_tab(,%eax,4)
fa_w:	movl $2, fmt			# only CVT.S/CVT.D take W/L sources
	jmp fa_int
fa_l:	movl $3, fmt
fa_int:	cmpl $32, %eax
	je f_cvts
	cmpl $33, %eax
	je f_cvtd
	jmp f_unimp

f_unimp:				# Unimplemented Operation
	orl $F_E, f_cause
	jmp f_trap

# load operand register n (eax) of format fmt onto the x87 stack
ld_op:	cmpl $1, fmt
	je 1f
	ja 2f
	call fs32
	flds (%eax)
	ret
1:	call fs64
	fldl (%eax)
	ret
2:	cmpl $3, fmt
	je 3f
	call fs32
	fildl (%eax)
	ret
3:	call fs64
	fildll (%eax)
	ret
ld_fs:	FIELD_FS %eax
	jmp ld_op
ld_ft:	FIELD_FT %eax
	jmp ld_op

# check_in(eax = register, fmt S/D): NaN or denormal operands are
# Unimplemented on the VR4300 (signalling NaN: Invalid)
check_in:
	cmpl $1, fmt
	je 1f
	call fs32
	movl (%eax), %eax
	movl %eax, %edx
	andl $0x7F800000, %edx
	jz 3f				# zero or denormal
	cmpl $0x7F800000, %edx
	jne 9f
	testl $0x007FFFFF, %eax		# infinity is fine
	jz 9f
	jmp 5f				# NaN
3:	testl $0x007FFFFF, %eax
	jz 9f
	jmp 6f				# denormal
1:	call fs64
	movl 4(%eax), %edx
	movl (%eax), %eax
	movl %edx, %ecx
	andl $0x7FF00000, %ecx
	jz 4f
	cmpl $0x7FF00000, %ecx
	jne 9f
	andl $0x000FFFFF, %edx
	orl %eax, %edx
	jz 9f
	jmp 5f
4:	andl $0x000FFFFF, %edx
	orl %eax, %edx
	jz 9f
6:	orl $F_E, f_cause		# denormal
	ret
5:	orl $F_E, f_cause		# NaN (sNaN would be V; both trap here)
9:	ret
chk_fs:	FIELD_FS %eax
	jmp check_in
chk_ft:	FIELD_FT %eax
	jmp check_in

# x87 status -> cause bits
x87_cause:
	fnstsw %ax
	xorl %edx, %edx
	testb $0x01, %al		# IE
	jz 1f
	orl $F_V, %edx
1:	testb $0x04, %al		# ZE
	jz 2f
	orl $F_Z, %edx
2:	testb $0x08, %al		# OE
	jz 3f
	orl $F_O, %edx
3:	testb $0x10, %al		# UE
	jz 4f
	orl $F_U, %edx
4:	testb $0x20, %al		# PE
	jz 5f
	orl $F_I, %edx
5:	orl %edx, f_cause
	ret

# store st(0) to fd in format fmt (with the rounding of that format),
# merge the cause, trap if enabled
st_fd:	cmpl $1, fmt
	je 1f
	fstps ft_r
	call x87_cause
	call underflow_s
	jmp 2f
1:	fstpl ft_r
	call x87_cause
	call underflow_d
2:	call f_commit
	FIELD_FD %eax
	cmpl $1, fmt
	je 3f
	call fs32
	movl ft_r, %edx
	movl %edx, (%eax)
	ret
3:	call fs64
	movl ft_r, %edx
	movl %edx, (%eax)
	movl ft_r+4, %edx
	movl %edx, 4(%eax)
	ret

# a denormal result is Unimplemented unless FS flushes it to zero
underflow_s:
	movl ft_r, %eax
	testl $0x7F800000, %eax
	jnz 9f
	testl $0x007FFFFF, %eax
	jz 9f
	jmp uf_common
underflow_d:
	movl ft_r+4, %eax
	testl $0x7FF00000, %eax
	jnz 9f
	movl %eax, %edx
	andl $0x000FFFFF, %edx
	orl ft_r, %edx
	jz 9f
uf_common:
	testl $0x01000000, fcr31	# FS: flush to zero (U and I)
	jz 1f
	andl $0x80000000, ft_r		# (single: sign kept; double: low word 0)
	cmpl $1, fmt
	jne 2f
	movl $0, ft_r
	andl $0x80000000, ft_r+4
2:	orl $F_U|F_I, f_cause
	ret
1:	orl $F_E, f_cause
9:	ret

# f_commit -- Cause = f_cause; trap if an enabled cause or E; else Flags |=
f_commit:
	movl f_cause, %eax
	movl fcr31, %edx
	andl $~0x0003F000, %edx
	movl %eax, %ecx
	shll $12, %ecx
	orl %ecx, %edx
	movl %edx, fcr31
	movl %edx, %ecx
	shrl $7, %ecx
	andl $0x1F, %ecx
	orl $F_E, %ecx
	testl %ecx, %eax
	jnz f_trap2
	andl $0x1F, %eax
	shll $2, %eax
	orl %eax, fcr31
	ret
f_trap2:
	fninit
	fldcw fpu_cw
	jmp exc_fpe
f_trap:	call f_commit			# (E always traps)
	ret

	.macro BINOP op
	call chk_fs
	call chk_ft
	call f_pending
	fnclex
	call ld_fs
	call ld_ft
	\op
	jmp st_fd
	.endm
# f_pending -- input checks found E: trap before computing
f_pending:
	testl $F_E, f_cause
	jz 1f
	jmp f_trap
1:	ret

f_add:	BINOP faddp
f_sub:	BINOP fsubrp			# st1 - st0 (AT&T reverses fsubp)
f_mul:	BINOP fmulp
f_div:	BINOP fdivrp
f_sqrt:	call chk_fs
	call f_pending
	fnclex
	call ld_fs
	fsqrt
	jmp st_fd
f_abs:	call chk_fs
	call f_pending
	fnclex
	call ld_fs
	fabs
	jmp st_fd
f_neg:	call chk_fs
	call f_pending
	fnclex
	call ld_fs
	fchs
	jmp st_fd
f_mov:	FIELD_FS %eax			# raw copy, no exceptions
	cmpl $1, fmt
	je 1f
	call fs32
	movl (%eax), %ecx
	FIELD_FD %eax
	call fs32
	movl %ecx, (%eax)
	ret
1:	call fs64
	movl (%eax), %ecx
	movl 4(%eax), %edx
	FIELD_FD %eax
	call fs64
	movl %ecx, (%eax)
	movl %edx, 4(%eax)
	ret

# conversions
f_cvts:	cmpl $0, fmt
	je f_unimp			# CVT.S.S
	cmpl $1, fmt
	jne 1f
	call chk_fs
	call f_pending
1:	fnclex
	call ld_fs
	movl $0, fmt			# result format
	jmp st_fd
f_cvtd:	cmpl $1, fmt
	je f_unimp			# CVT.D.D
	cmpl $0, fmt
	jne 1f
	call chk_fs
	call f_pending
1:	fnclex
	call ld_fs
	movl $1, fmt
	jmp st_fd

# to integer with a given x87 rounding control (eax = control word or 0 for
# the current mode), ecx = 0 word / 1 long
to_int:	pushl %eax
	pushl %ecx
	call chk_fs
	call f_pending
	popl %ecx
	popl %eax
	testl %eax, %eax
	jz 1f
	movl %eax, ti_cw
	fldcw ti_cw
1:	fnclex
	pushl %ecx
	call ld_fs
	popl %ecx
	testl %ecx, %ecx
	jnz 2f
	fistpl ft_r
	jmp 3f
2:	fistpll ft_r
3:	call x87_cause
	fldcw fpu_cw
	testl $F_V, f_cause		# out of range: Unimplemented
	jz 4f
	andl $~F_V, f_cause
	orl $F_E, f_cause
4:	call f_commit
	FIELD_FD %eax
	cmpl $0, ti_long
	je 5f
	call fs64
	movl ft_r, %edx
	movl %edx, (%eax)
	movl ft_r+4, %edx
	movl %edx, 4(%eax)
	ret
5:	call fs32
	movl ft_r, %edx
	movl %edx, (%eax)
	ret
	.bss
ti_cw:	.space 4
ti_long:	.space 4
	.text
	.macro TOINT cw, long
	movl $\long, ti_long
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

# C.cond.fmt: cond bits 0 unordered, 1 equal, 2 less; bit 3 signalling
f_cmp:	call chk_fs
	call chk_ft
	movl f_cause, %eax		# NaN inputs here are fine (no E)
	andl $~F_E, %eax
	movl %eax, f_cause
	fnclex
	call ld_ft
	call ld_fs			# st0 = fs, st1 = ft
	fucomip %st(1), %st
	fstp %st(0)
	setp %al			# unordered
	sete %dl			# equal (or unordered)
	setb %cl			# less (or unordered)
	xorl %esi, %esi
	testb %al, %al
	jnz 1f
	testb %dl, %dl
	jz 2f
	orl $2, %esi
2:	testb %cl, %cl
	jz 3f
	orl $4, %esi
	jmp 3f
1:	orl $1, %esi			# unordered
	testl $8, %ebx			# signalling compare: Invalid
	jz 3f
	orl $F_V, f_cause
3:	andl %ebx, %esi			# cond bits 2..0
	andl $7, %esi
	call f_commit
	andl $~0x00800000, fcr31
	testl %esi, %esi
	jz 4f
	orl $0x00800000, fcr31
4:	ret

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
	jmp exc_ri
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
