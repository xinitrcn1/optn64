# optn64 LLE core: VR4300 integer instructions, branches and jumps.
#
# Register pairs are little-endian 64-bit values (low word first).  32-bit
# operations sign-extend their results; SRA/SRAV shift the full 64-bit
# value before truncating (VR4300 behaviour, see n64-systemtest
# tests/arithmetic).  Multiply/divide charge their latency in cycles
# (VR4300 User's Manual, instruction timing: MULT 5, DMULT 8, DIV 37,
# DDIV 69 including the issue cycle).

	.include "defs.inc"
	.include "lle.inc"

	.macro CHARGE n
	addl $\n, cyc_lo
	adcl $0, cyc_hi
	.endm

	.text

# ------------------------------------------------------------------ SPECIAL

	.section .rodata
	.balign 4
sp_tab:
	.long s_sll, exc_ri, s_srl, s_sra, s_sllv, exc_ri, s_srlv, s_srav	# 00
	.long s_jr, s_jalr, exc_ri, exc_ri, s_syscall, s_break, exc_ri, s_sync	# 08
	.long s_mfhi, s_mthi, s_mflo, s_mtlo, s_dsllv, exc_ri, s_dsrlv, s_dsrav	# 10
	.long s_mult, s_multu, s_div, s_divu, s_dmult, s_dmultu, s_ddiv, s_ddivu # 18
	.long s_add, s_addu, s_sub, s_subu, s_and, s_or, s_xor, s_nor		# 20
	.long exc_ri, exc_ri, s_slt, s_sltu, s_dadd, s_daddu, s_dsub, s_dsubu	# 28
	.long s_tge, s_tgeu, s_tlt, s_tltu, s_teq, exc_ri, s_tne, exc_ri	# 30
	.long s_dsll, exc_ri, s_dsrl, s_dsra, s_dsll32, exc_ri, s_dsrl32, s_dsra32 # 38
	.text

	.globl op_special
op_special:
	movl %ebx, %eax
	andl $63, %eax
	jmp *sp_tab(,%eax,4)

# shifts by sa (32-bit)
s_sll:	F_RT %ecx
	movl gpr(,%ecx,8), %eax
	F_SA %ecx
	shll %cl, %eax
	jmp set_rd32
s_srl:	F_RT %ecx
	movl gpr(,%ecx,8), %eax
	F_SA %ecx
	shrl %cl, %eax
	jmp set_rd32
s_sra:	F_RT %ecx			# 64-bit arithmetic shift, keep 32 bits
	movl gpr(,%ecx,8), %eax
	movl gpr+4(,%ecx,8), %edx
	F_SA %ecx
	shrdl %cl, %edx, %eax
	jmp set_rd32
s_sllv:	F_RS %ecx
	movl gpr(,%ecx,8), %ecx
	F_RT %edx
	movl gpr(,%edx,8), %eax
	shll %cl, %eax			# x86 masks the count to 5 bits
	jmp set_rd32
s_srlv:	F_RS %ecx
	movl gpr(,%ecx,8), %ecx
	F_RT %edx
	movl gpr(,%edx,8), %eax
	shrl %cl, %eax
	jmp set_rd32
s_srav:	F_RS %ecx
	movl gpr(,%ecx,8), %ecx
	andl $31, %ecx
	F_RT %edx
	movl gpr(,%edx,8), %eax
	movl gpr+4(,%edx,8), %edx
	shrdl %cl, %edx, %eax
	jmp set_rd32

# set_rd32: rd = sign-extended eax ; set_rd: rd = edx:eax
set_rd32:
	cltd
set_rd:
	F_RD %ecx
	SETG %ecx
	ret

s_jr:	F_RS %ecx
	movl gpr(,%ecx,8), %eax
	movl gpr+4(,%ecx,8), %edx
	jmp jump_to
s_jalr:	F_RS %ecx
	pushl gpr+4(,%ecx,8)		# read before rd may overwrite rs
	pushl gpr(,%ecx,8)
	call link64			# link: after this jump's delay slot
	call set_rd
	popl %eax
	popl %edx
	jmp jump_to
# link64 -> edx:eax = pc + 4 (64-bit)
link64:	movl pc, %eax
	movl pc_hi, %edx
	addl $4, %eax
	adcl $0, %edx
	ret

s_syscall:
	movl $EXC_SYS, %eax
	jmp exc_raise
s_break:
	movl $EXC_BP, %eax
	jmp exc_raise
s_sync:	ret

# HI/LO
s_mfhi:	call hilo_wait
	movl r_hi, %eax
	movl r_hi+4, %edx
	jmp set_rd
s_mflo:	call hilo_wait
	movl r_lo, %eax
	movl r_lo+4, %edx
	jmp set_rd
s_mthi:	F_RS %ecx
	movl gpr(,%ecx,8), %eax
	movl gpr+4(,%ecx,8), %edx
	movl %eax, r_hi
	movl %edx, r_hi+4
	ret
s_mtlo:	F_RS %ecx
	movl gpr(,%ecx,8), %eax
	movl gpr+4(,%ecx,8), %edx
	movl %eax, r_lo
	movl %edx, r_lo+4
	ret
hilo_wait:				# (latency is charged at issue)
	ret

# 64-bit variable shifts
s_dsllv:
	call need64
	F_RS %ecx
	movl gpr(,%ecx,8), %ecx
	andl $63, %ecx
	jmp dshl
s_dsrlv:
	call need64
	F_RS %ecx
	movl gpr(,%ecx,8), %ecx
	andl $63, %ecx
	jmp dshr
s_dsrav:
	call need64
	F_RS %ecx
	movl gpr(,%ecx,8), %ecx
	andl $63, %ecx
	jmp dsar
s_dsll:	call need64
	F_SA %ecx
	jmp dshl
s_dsrl:	call need64
	F_SA %ecx
	jmp dshr
s_dsra:	call need64
	F_SA %ecx
	jmp dsar
s_dsll32:
	call need64
	F_SA %ecx
	addl $32, %ecx
	jmp dshl
s_dsrl32:
	call need64
	F_SA %ecx
	addl $32, %ecx
	jmp dshr
s_dsra32:
	call need64
	F_SA %ecx
	addl $32, %ecx
	jmp dsar

# rd = rt shifted by ecx (0..63)
dshl:	F_RT %edx
	movl gpr(,%edx,8), %eax
	movl gpr+4(,%edx,8), %edx
	testl $32, %ecx
	jz 1f
	movl %eax, %edx
	xorl %eax, %eax
1:	shldl %cl, %eax, %edx
	shll %cl, %eax
	jmp set_rd
dshr:	F_RT %edx
	movl gpr(,%edx,8), %eax
	movl gpr+4(,%edx,8), %edx
	testl $32, %ecx
	jz 1f
	movl %edx, %eax
	xorl %edx, %edx
1:	shrdl %cl, %edx, %eax
	shrl %cl, %edx
	jmp set_rd
dsar:	F_RT %edx
	movl gpr(,%edx,8), %eax
	movl gpr+4(,%edx,8), %edx
	testl $32, %ecx
	jz 1f
	movl %edx, %eax
	sarl $31, %edx
1:	shrdl %cl, %edx, %eax
	sarl %cl, %edx
	jmp set_rd

# ---- multiply / divide
	.macro RSRT
	F_RS %esi
	F_RT %edi
	.endm

s_mult:					# rs (64-bit) times rt sign-extended from
	CHARGE 4			# bit 34; the low 64 bits of the product
	pushl %esi			# split into HI/LO (n64-systemtest MULT)
	pushl %edi
	call ld_ab			# (rs is used whole, rt as 35 bits)
	movl m_b+4, %eax
	shll $29, %eax
	sarl $29, %eax
	movl %eax, m_b+4
	call mul64u
	movl m_p, %eax
	movl m_p+4, %edx
	jmp set_hilo32
s_multu:
	CHARGE 4
	pushl %esi
	pushl %edi
	RSRT
	movl gpr(,%esi,8), %eax
	mull gpr(,%edi,8)
set_hilo32:				# lo = sext(eax), hi = sext(edx)
	movl %edx, %ecx
	cltd
	movl %eax, r_lo
	movl %edx, r_lo+4
	movl %ecx, %eax
	cltd
	movl %eax, r_hi
	movl %edx, r_hi+4
	popl %edi
	popl %esi
	ret

s_div:
	CHARGE 36
	pushl %esi
	pushl %edi
	RSRT
	movl gpr(,%esi,8), %eax
	movl gpr(,%edi,8), %ecx
	testl %ecx, %ecx
	jz 1f
	cmpl $-1, %ecx			# 0x80000000 / -1 would trap on x86
	jne 2f
	cmpl $0x80000000, %eax
	jne 2f
	xorl %edx, %edx			# lo = 0x80000000, hi = 0
	jmp 3f
2:	cltd
	idivl %ecx			# eax = quotient (lo), edx = remainder (hi)
	jmp set_hilo32
1:	movl %eax, %edx			# divide by zero: hi = rs,
	testl %eax, %eax		# lo = rs < 0 ? 1 : -1
	movl $-1, %eax
	jns 3f
	movl $1, %eax
3:	jmp set_hilo32

s_divu:
	CHARGE 36
	pushl %esi
	pushl %edi
	RSRT
	movl gpr(,%esi,8), %eax
	movl gpr(,%edi,8), %ecx
	testl %ecx, %ecx
	jz 1f
	xorl %edx, %edx
	divl %ecx
	jmp set_hilo32
1:	movl %eax, %edx			# lo = -1, hi = rs
	movl $-1, %eax
	jmp set_hilo32

	.bss
m_a:	.space 8
m_b:	.space 8
m_p:	.space 16
m_neg:	.space 4
	.text

# mul64u: m_p (128) = m_a * m_b (unsigned)
mul64u:
	movl m_a, %eax
	mull m_b
	movl %eax, m_p
	movl %edx, m_p+4
	movl m_a+4, %eax
	mull m_b+4
	movl %eax, m_p+8
	movl %edx, m_p+12
	movl m_a, %eax
	mull m_b+4
	addl %eax, m_p+4
	adcl %edx, m_p+8
	adcl $0, m_p+12
	movl m_a+4, %eax
	mull m_b
	addl %eax, m_p+4
	adcl %edx, m_p+8
	adcl $0, m_p+12
	ret

# load m_a = rs, m_b = rt
ld_ab:	F_RS %ecx
	movl gpr(,%ecx,8), %eax
	movl %eax, m_a
	movl gpr+4(,%ecx,8), %eax
	movl %eax, m_a+4
	F_RT %ecx
	movl gpr(,%ecx,8), %eax
	movl %eax, m_b
	movl gpr+4(,%ecx,8), %eax
	movl %eax, m_b+4
	ret

# abs64 of the operand at (%ecx); flips m_neg when negative
abs_neg:
	cmpl $0, 4(%ecx)
	jns 1f
	notl (%ecx)
	notl 4(%ecx)
	addl $1, (%ecx)
	adcl $0, 4(%ecx)
	xorl $1, m_neg
1:	ret

set_hilo128:				# lo = m_p[0..7], hi = m_p[8..15]
	movl m_p, %eax
	movl %eax, r_lo
	movl m_p+4, %eax
	movl %eax, r_lo+4
	movl m_p+8, %eax
	movl %eax, r_hi
	movl m_p+12, %eax
	movl %eax, r_hi+4
	ret

s_dmultu:
	call need64
	CHARGE 7
	call ld_ab
	call mul64u
	jmp set_hilo128
s_dmult:
	call need64
	CHARGE 7
	call ld_ab
	movl $0, m_neg
	movl $m_a, %ecx
	call abs_neg
	movl $m_b, %ecx
	call abs_neg
	call mul64u
	cmpl $0, m_neg
	je set_hilo128
	notl m_p			# negate the 128-bit product
	notl m_p+4
	notl m_p+8
	notl m_p+12
	addl $1, m_p
	adcl $0, m_p+4
	adcl $0, m_p+8
	adcl $0, m_p+12
	jmp set_hilo128

# div64u: m_a / m_b -> quotient m_p[0..7], remainder m_p[8..15]
div64u:
	pushl %esi
	pushl %edi
	pushl %ebx
	movl m_a, %eax			# quotient (shifts in from the dividend)
	movl m_a+4, %edx
	xorl %esi, %esi			# remainder
	xorl %edi, %edi
	movl $64, %ecx
1:	shll $1, %eax
	rcll $1, %edx
	rcll $1, %esi
	rcll $1, %edi
	cmpl m_b+4, %edi
	jb 3f
	ja 2f
	cmpl m_b, %esi
	jb 3f
2:	subl m_b, %esi
	sbbl m_b+4, %edi
	orl $1, %eax
3:	decl %ecx
	jnz 1b
	movl %eax, m_p
	movl %edx, m_p+4
	movl %esi, m_p+8
	movl %edi, m_p+12
	popl %ebx
	popl %edi
	popl %esi
	ret

s_ddivu:
	call need64
	CHARGE 68
	call ld_ab
	movl m_b, %eax
	orl m_b+4, %eax
	jz 1f
	call div64u
	jmp set_hilo128
1:	movl $-1, r_lo			# lo = -1, hi = rs
	movl $-1, r_lo+4
	movl m_a, %eax
	movl %eax, r_hi
	movl m_a+4, %eax
	movl %eax, r_hi+4
	ret

s_ddiv:
	call need64
	CHARGE 68
	call ld_ab
	movl m_b, %eax
	orl m_b+4, %eax
	jz 1f
	cmpl $-1, m_b			# INT64_MIN / -1: lo = INT64_MIN, hi = 0
	jne 2f
	cmpl $-1, m_b+4
	jne 2f
	cmpl $0, m_a
	jne 2f
	cmpl $0x80000000, m_a+4
	jne 2f
	movl $0, r_lo
	movl $0x80000000, r_lo+4
	movl $0, r_hi
	movl $0, r_hi+4
	ret
2:	movl $0, m_neg
	movl m_a+4, %eax		# the remainder takes the dividend's sign
	pushl %eax
	movl $m_a, %ecx
	call abs_neg
	movl $m_b, %ecx
	call abs_neg
	call div64u
	cmpl $0, m_neg
	je 3f
	notl m_p
	notl m_p+4
	addl $1, m_p
	adcl $0, m_p+4
3:	popl %eax
	testl %eax, %eax
	jns 4f
	notl m_p+8
	notl m_p+12
	addl $1, m_p+8
	adcl $0, m_p+12
4:	jmp set_hilo128
1:	movl m_a, %eax			# divide by zero
	movl %eax, r_hi
	movl m_a+4, %eax
	movl %eax, r_hi+4
	movl $-1, r_lo
	movl $-1, r_lo+4
	testl %eax, %eax
	jns 5f
	movl $1, r_lo
	movl $0, r_lo+4
5:	ret

# ---- add/sub/logic (register)
s_add:	F_RS %ecx
	movl gpr(,%ecx,8), %eax
	F_RT %ecx
	addl gpr(,%ecx,8), %eax
	jo exc_ov
	jmp set_rd32
s_addu:	F_RS %ecx
	movl gpr(,%ecx,8), %eax
	F_RT %ecx
	addl gpr(,%ecx,8), %eax
	jmp set_rd32
s_sub:	F_RS %ecx
	movl gpr(,%ecx,8), %eax
	F_RT %ecx
	subl gpr(,%ecx,8), %eax
	jo exc_ov
	jmp set_rd32
s_subu:	F_RS %ecx
	movl gpr(,%ecx,8), %eax
	F_RT %ecx
	subl gpr(,%ecx,8), %eax
	jmp set_rd32

	.macro LOGIC op
	F_RS %ecx
	movl gpr(,%ecx,8), %eax
	movl gpr+4(,%ecx,8), %edx
	F_RT %ecx
	\op gpr(,%ecx,8), %eax
	\op gpr+4(,%ecx,8), %edx
	.endm
s_and:	LOGIC andl
	jmp set_rd
s_or:	LOGIC orl
	jmp set_rd
s_xor:	LOGIC xorl
	jmp set_rd
s_nor:	LOGIC orl
	notl %eax
	notl %edx
	jmp set_rd

s_dadd:	call need64
	F_RS %ecx
	movl gpr(,%ecx,8), %eax
	movl gpr+4(,%ecx,8), %edx
	F_RT %ecx
	addl gpr(,%ecx,8), %eax
	adcl gpr+4(,%ecx,8), %edx
	jo exc_ov
	jmp set_rd
s_daddu:
	call need64
	F_RS %ecx
	movl gpr(,%ecx,8), %eax
	movl gpr+4(,%ecx,8), %edx
	F_RT %ecx
	addl gpr(,%ecx,8), %eax
	adcl gpr+4(,%ecx,8), %edx
	jmp set_rd
s_dsub:	call need64
	F_RS %ecx
	movl gpr(,%ecx,8), %eax
	movl gpr+4(,%ecx,8), %edx
	F_RT %ecx
	subl gpr(,%ecx,8), %eax
	sbbl gpr+4(,%ecx,8), %edx
	jo exc_ov
	jmp set_rd
s_dsubu:
	call need64
	F_RS %ecx
	movl gpr(,%ecx,8), %eax
	movl gpr+4(,%ecx,8), %edx
	F_RT %ecx
	subl gpr(,%ecx,8), %eax
	sbbl gpr+4(,%ecx,8), %edx
	jmp set_rd

exc_ov:	movl $EXC_OV, %eax
	jmp exc_raise

# cmp64: compare rs (edx:eax after load) with the operand at (%ecx):
# flags of the high-word compare, or of the low-word compare when equal.
# The callers branch with signed (hi) / unsigned (lo) conditions themselves.

# lt64s / lt64u(esi = &a, ecx = &b) -> eax = a < b (64-bit), signed / unsigned
lt64s:	movl 4(%esi), %edx
	cmpl 4(%ecx), %edx
	jl 1f
	jg 2f
	jmp 3f
lt64u:	movl 4(%esi), %edx
	cmpl 4(%ecx), %edx
	jb 1f
	ja 2f
3:	movl (%esi), %edx
	cmpl (%ecx), %edx
	jb 1f
2:	xorl %eax, %eax
	ret
1:	movl $1, %eax
	ret

	.macro PTRS			# esi = &gpr[rs], ecx = &gpr[rt]
	F_RS %esi
	F_RT %ecx
	leal gpr(,%esi,8), %esi
	leal gpr(,%ecx,8), %ecx
	.endm
	.macro PTRI			# esi = &gpr[rs], ecx = &ti_b (sign-extended imm)
	F_IMM %eax
	movl %eax, ti_b
	sarl $31, %eax
	movl %eax, ti_b+4
	F_RS %esi
	leal gpr(,%esi,8), %esi
	movl $ti_b, %ecx
	.endm

s_slt:	PTRS
	call lt64s
	xorl %edx, %edx
	jmp set_rd
s_sltu:	PTRS
	call lt64u
	xorl %edx, %edx
	jmp set_rd

# ---- traps (64-bit compares)
	.macro TRAP_LT signed, invert
	PTRS
	.if \signed
	call lt64s
	.else
	call lt64u
	.endif
	.if \invert
	xorl $1, %eax
	.endif
	testl %eax, %eax
	jnz exc_tr
	ret
	.endm
s_tge:	TRAP_LT 1, 1
s_tgeu:	TRAP_LT 0, 1
s_tlt:	TRAP_LT 1, 0
s_tltu:	TRAP_LT 0, 0
s_teq:	call eq_rs_rt
	jz exc_tr
	ret
s_tne:	call eq_rs_rt
	jnz exc_tr
	ret
exc_tr:	movl $EXC_TR, %eax
	jmp exc_raise

# eq_rs_rt -> ZF set when rs == rt (64-bit)
eq_rs_rt:
	F_RS %esi
	F_RT %ecx
	movl gpr(,%esi,8), %eax
	movl gpr+4(,%esi,8), %edx
	xorl gpr(,%ecx,8), %eax
	xorl gpr+4(,%ecx,8), %edx
	orl %edx, %eax
	ret

# ------------------------------------------------------------------ REGIMM

	.section .rodata
	.balign 4
ri_tab:
	.long r_bltz, r_bgez, r_bltzl, r_bgezl, exc_ri, exc_ri, exc_ri, exc_ri
	.long r_tgei, r_tgeiu, r_tlti, r_tltiu, r_teqi, exc_ri, r_tnei, exc_ri
	.long r_bltzal, r_bgezal, r_bltzall, r_bgezall, exc_ri, exc_ri, exc_ri, exc_ri
	.long exc_ri, exc_ri, exc_ri, exc_ri, exc_ri, exc_ri, exc_ri, exc_ri
	.text

	.globl op_regimm
op_regimm:
	F_RT %eax
	jmp *ri_tab(,%eax,4)

# rs_sign -> SF of rs (64-bit: the high word)
	.macro RS_HI
	F_RS %ecx
	movl gpr+4(,%ecx,8), %eax
	testl %eax, %eax
	.endm

r_bltz:	RS_HI
	js branch_taken
	jmp not_taken
r_bgez:	RS_HI
	jns branch_taken
	jmp not_taken
r_bltzl:
	RS_HI
	js branch_taken
	jmp branch_skip
r_bgezl:
	RS_HI
	jns branch_taken
	jmp branch_skip
# and-link forms: rs is read before r31 is written (rs may be r31)
r_bltzal:
	call link_ra
	js branch_taken
	jmp not_taken
r_bgezal:
	call link_ra
	jns branch_taken
	jmp not_taken
r_bltzall:
	call link_ra
	js branch_taken
	jmp branch_skip
r_bgezall:
	call link_ra
	jns branch_taken
	jmp branch_skip

# link_ra -- r31 = cur_pc + 8; returns with SF = sign of the old rs
link_ra:
	F_RS %ecx
	pushl gpr+4(,%ecx,8)
	call link64
	movl %eax, gpr+31*8
	movl %edx, gpr+31*8+4
	popl %eax
	testl %eax, %eax
	ret

# immediate traps: rs against sign-extended imm (64-bit)
	.macro TRAPI signed, invert
	PTRI
	.if \signed
	call lt64s
	.else
	call lt64u
	.endif
	.if \invert
	xorl $1, %eax
	.endif
	testl %eax, %eax
	jnz exc_tr
	ret
	.endm
	.bss
ti_b:	.space 8
	.text
r_tgei:	TRAPI 1, 1
r_tgeiu:
	TRAPI 0, 1
r_tlti:	TRAPI 1, 0
r_tltiu:
	TRAPI 0, 0
r_teqi:	call eq_rs_imm
	jz exc_tr
	ret
r_tnei:	call eq_rs_imm
	jnz exc_tr
	ret
eq_rs_imm:
	F_RS %esi
	F_IMM %eax
	movl %eax, %edx
	sarl $31, %edx
	xorl gpr(,%esi,8), %eax
	xorl gpr+4(,%esi,8), %edx
	orl %edx, %eax
	ret

# ------------------------------------------------------------------ branches

# branch_taken: npc = cur_pc + 4 + (imm << 2); the next instruction is the
# delay slot.  branch_skip (likely, not taken): the delay slot is skipped.
	.globl branch_taken, branch_skip, jump_to
branch_taken:				# pc + (imm << 2), 64-bit: pc is the
	F_IMM %eax			# next fetch, which in a jump's delay
	shll $2, %eax			# slot is the jump target (n64-systemtest
	cltd				# "Within delay slot of J")
	addl pc, %eax
	adcl pc_hi, %edx
jump_to:				# npc = edx:eax
	movl %eax, npc
	movl %edx, npc_hi
	movl $1, ds_next
	.ifdef DEBUG
	movl trace_ring+65536*4, %ecx	# record the target
	movl %eax, trace_ring(,%ecx,4)
	incl %ecx
	andl $65535, %ecx
	movl %ecx, trace_ring+65536*4
	.endif
	ret
branch_skip:				# a likely branch not taken: the skipped
	addl $1, cyc_lo			# delay slot still takes its cycle
	adcl $0, cyc_hi
	movl npc, %eax
	movl npc_hi, %edx
	movl %eax, pc
	movl %edx, pc_hi
	addl $4, %eax
	adcl $0, %edx
	movl %eax, npc
	movl %edx, npc_hi
	ret
not_taken:
	movl $1, ds_next
	ret

	.globl op_j, op_jal
op_j:	movl %ebx, %eax
	andl $0x03FFFFFF, %eax
	shll $2, %eax
	movl pc, %edx			# region of the delay slot (64-bit)
	andl $0xF0000000, %edx
	orl %edx, %eax
	movl pc_hi, %edx
	jmp jump_to
op_jal:	call link64			# (pc+4: right even in a delay slot)
	movl %eax, gpr+31*8
	movl %edx, gpr+31*8+4
	jmp op_j

	.macro BR_EQ likely, ne
	call eq_rs_rt
	.if \ne
	jnz branch_taken
	.else
	jz branch_taken
	.endif
	.if \likely
	jmp branch_skip
	.else
	jmp not_taken
	.endif
	.endm
	.globl op_beq, op_bne, op_beql, op_bnel, op_blez, op_bgtz, op_blezl, op_bgtzl
op_beq:	BR_EQ 0, 0
op_bne:	BR_EQ 0, 1
op_beql:
	BR_EQ 1, 0
op_bnel:
	BR_EQ 1, 1

# rs <= 0 (64-bit signed): ZF/SF from le0 -> eax = 1 when <= 0
le0:	F_RS %ecx
	movl gpr+4(,%ecx,8), %eax
	testl %eax, %eax
	js 1f
	jnz 2f
	cmpl $0, gpr(,%ecx,8)
	je 1f
2:	xorl %eax, %eax
	ret
1:	movl $1, %eax
	ret
op_blez:
	call le0
	testl %eax, %eax
	jnz branch_taken
	jmp not_taken
op_bgtz:
	call le0
	testl %eax, %eax
	jz branch_taken
	jmp not_taken
op_blezl:
	call le0
	testl %eax, %eax
	jnz branch_taken
	jmp branch_skip
op_bgtzl:
	call le0
	testl %eax, %eax
	jz branch_taken
	jmp branch_skip

# ------------------------------------------------------------------ immediates

# set_rt: rt = edx:eax ; set_rt32: rt = sign-extended eax
set_rt32:
	cltd
set_rt:	F_RT %ecx
	SETG %ecx
	ret

	.globl op_addi, op_addiu, op_slti, op_sltiu, op_andi, op_ori, op_xori, op_lui
	.globl op_daddi, op_daddiu
op_addi:
	F_RS %ecx
	movl gpr(,%ecx,8), %eax
	F_IMM %edx
	addl %edx, %eax
	jo exc_ov
	jmp set_rt32
op_addiu:
	F_RS %ecx
	movl gpr(,%ecx,8), %eax
	F_IMM %edx
	addl %edx, %eax
	jmp set_rt32
op_daddi:
	call need64
	F_RS %ecx
	F_IMM %eax
	cltd
	addl gpr(,%ecx,8), %eax
	adcl gpr+4(,%ecx,8), %edx
	jo exc_ov
	jmp set_rt
op_daddiu:
	call need64
	F_RS %ecx
	F_IMM %eax
	cltd
	addl gpr(,%ecx,8), %eax
	adcl gpr+4(,%ecx,8), %edx
	jmp set_rt
op_slti:
	PTRI
	call lt64s
	xorl %edx, %edx
	jmp set_rt
op_sltiu:
	PTRI
	call lt64u
	xorl %edx, %edx
	jmp set_rt
op_andi:
	F_RS %ecx
	F_UIMM %eax
	andl gpr(,%ecx,8), %eax
	xorl %edx, %edx
	jmp set_rt
op_ori:	F_RS %ecx
	F_UIMM %eax
	orl gpr(,%ecx,8), %eax
	movl gpr+4(,%ecx,8), %edx
	jmp set_rt
op_xori:
	F_RS %ecx
	F_UIMM %eax
	xorl gpr(,%ecx,8), %eax
	movl gpr+4(,%ecx,8), %edx
	jmp set_rt
op_lui:	movl %ebx, %eax
	shll $16, %eax
	jmp set_rt32
