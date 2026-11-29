# optn64 core: helpers for instructions whose templates just call out.
# All take eax=insn, edx=epc (see tools/mips.spec "hop").

	.include "defs.inc"

	.text

	.macro FIELD_RS dst
	movl %eax, \dst
	shrl $21, \dst
	andl $31, \dst
	.endm
	.macro FIELD_RT dst
	movl %eax, \dst
	shrl $16, \dst
	andl $31, \dst
	.endm

# ------------------------------------------------------------------ 64-bit mul/div

# mul64u(esi=&a, edi=&b) -> r_lo:r_hi = full 128-bit unsigned product
mul64u:
	pushl %ebx
	pushl %ebp
	subl $16, %esp			# 128-bit accumulator at (%esp)
	movl (%esi), %eax		# a0*b0
	mull (%edi)
	movl %eax, (%esp)
	movl %edx, 4(%esp)
	movl 4(%esi), %eax		# a1*b1
	mull 4(%edi)
	movl %eax, 8(%esp)
	movl %edx, 12(%esp)
	movl (%esi), %eax		# a0*b1
	mull 4(%edi)
	addl %eax, 4(%esp)
	adcl %edx, 8(%esp)
	adcl $0, 12(%esp)
	movl 4(%esi), %eax		# a1*b0
	mull (%edi)
	addl %eax, 4(%esp)
	adcl %edx, 8(%esp)
	adcl $0, 12(%esp)
	popl r_lo
	popl r_lo+4
	popl r_hi
	popl r_hi+4
	popl %ebp
	popl %ebx
	ret

	.globl op_dmultu, op_dmult
op_dmultu:
	pushl %esi
	pushl %edi
	FIELD_RS %esi
	FIELD_RT %edi
	movl %esi, %eax			# lazy high words: make them valid
	call gpr_canon
	movl %edi, %eax
	call gpr_canon
	leal gpr(,%esi,8), %esi
	leal gpr(,%edi,8), %edi
	call mul64u
	popl %edi
	popl %esi
	ret

op_dmult:
	pushl %esi
	pushl %edi
	FIELD_RS %esi
	FIELD_RT %edi
	movl %esi, %eax			# lazy high words: make them valid
	call gpr_canon
	movl %edi, %eax
	call gpr_canon
	leal gpr(,%esi,8), %esi
	leal gpr(,%edi,8), %edi
	call mul64u
	cmpl $0, 4(%esi)		# signed fix-up: hi -= (a<0 ? b : 0) + (b<0 ? a : 0)
	jge 1f
	movl (%edi), %eax
	movl 4(%edi), %edx
	subl %eax, r_hi
	sbbl %edx, r_hi+4
1:	cmpl $0, 4(%edi)
	jge 2f
	movl (%esi), %eax
	movl 4(%esi), %edx
	subl %eax, r_hi
	sbbl %edx, r_hi+4
2:	popl %edi
	popl %esi
	ret

# div64u(edx:eax = n, ecx:ebx = d) -> edx:eax = quotient, ecx:ebx = remainder
# Shift-subtract; d != 0.
div64u:
	pushl %esi
	pushl %edi
	pushl %ebp
	pushl %ecx			# d high at 4(%esp), d low at (%esp)
	pushl %ebx
	xorl %esi, %esi			# remainder edi:esi
	xorl %edi, %edi
	movl $64, %ebp
1:	addl %eax, %eax			# shift n left into the remainder
	rcll $1, %edx
	rcll $1, %esi
	rcll $1, %edi
	cmpl 4(%esp), %edi
	jb 3f
	ja 2f
	cmpl (%esp), %esi
	jb 3f
2:	subl (%esp), %esi
	sbbl 4(%esp), %edi
	orl $1, %eax			# quotient bit
3:	decl %ebp
	jnz 1b
	movl %esi, %ebx
	movl %edi, %ecx
	addl $8, %esp
	popl %ebp
	popl %edi
	popl %esi
	ret

	.globl op_ddivu, op_ddiv
op_ddivu:
	pushl %ebx
	pushl %esi
	pushl %edi
	FIELD_RS %esi
	FIELD_RT %edi
	movl %esi, %eax			# lazy high words: make them valid
	call gpr_canon
	movl %edi, %eax
	call gpr_canon
	leal gpr(,%esi,8), %esi
	leal gpr(,%edi,8), %edi
	movl (%edi), %ebx
	movl 4(%edi), %ecx
	movl %ebx, %eax
	orl %ecx, %eax
	jz 1f
	movl (%esi), %eax
	movl 4(%esi), %edx
	call div64u
	jmp 2f
1:	movl (%esi), %ebx		# /0: lo = -1, hi = n
	movl 4(%esi), %ecx
	movl $-1, %eax
	movl $-1, %edx
2:	movl %eax, r_lo
	movl %edx, r_lo+4
	movl %ebx, r_hi
	movl %ecx, r_hi+4
	popl %edi
	popl %esi
	popl %ebx
	ret

op_ddiv:
	pushl %ebx
	pushl %esi
	pushl %edi
	pushl %ebp
	FIELD_RS %esi
	FIELD_RT %edi
	movl %esi, %eax			# lazy high words: make them valid
	call gpr_canon
	movl %edi, %eax
	call gpr_canon
	leal gpr(,%esi,8), %esi
	leal gpr(,%edi,8), %edi
	movl (%edi), %ebx
	movl 4(%edi), %ecx
	movl %ebx, %eax
	orl %ecx, %eax
	jz .Ldz
	movl (%esi), %eax
	movl 4(%esi), %edx
	xorl %ebp, %ebp			# bit0: negate quotient, bit1: negate remainder
	testl %edx, %edx
	jns 1f
	negl %eax
	adcl $0, %edx
	negl %edx
	movl $3, %ebp
1:	testl %ecx, %ecx
	jns 2f
	negl %ebx
	adcl $0, %ecx
	negl %ecx
	xorl $1, %ebp
2:	call div64u
	testl $1, %ebp
	jz 3f
	negl %eax
	adcl $0, %edx
	negl %edx
3:	testl $2, %ebp
	jz 4f
	negl %ebx
	adcl $0, %ecx
	negl %ecx
4:	jmp .Lstore
.Ldz:	movl (%esi), %ebx		# /0: lo = n<0 ? 1 : -1, hi = n
	movl 4(%esi), %ecx
	movl $-1, %eax
	movl $-1, %edx
	testl %ecx, %ecx
	jns .Lstore
	movl $1, %eax
	xorl %edx, %edx
.Lstore:
	movl %eax, r_lo
	movl %edx, r_lo+4
	movl %ebx, r_hi
	movl %ecx, r_hi+4
	popl %ebp
	popl %edi
	popl %esi
	popl %ebx
	ret

# ------------------------------------------------------------------ unaligned
# Guest register bytes are little-endian in gpr[], so the byte j places
# above the LSB of register r is at gpr + 8r + j.

# ea_rt(eax=insn) -> ebx = effective address, esi = &gpr[rt], ecx = addr & 7
ea_rt:
	FIELD_RS %ecx
	movl gpr(,%ecx,8), %ebx
	movswl %ax, %ecx
	addl %ecx, %ebx
	FIELD_RT %ecx
	leal gpr(,%ecx,8), %esi
	movl %ebx, %ecx
	andl $7, %ecx
	ret

	.bss
u_epc:	.space 4
u_rt0:	.space 4
	.text

	.macro UPROLOGUE
	pushl %ebx
	pushl %esi
	pushl %edi
	movl %edx, u_epc
	pushl %eax
	FIELD_RT %eax
	call gpr_canon			# partial 64-bit access: high word valid
	popl %eax
	call ea_rt
	.endm
	.macro UEPILOGUE
	popl %edi
	popl %esi
	popl %ebx
	ret
	.endm

# rd8(eax=addr) -> eax byte ; wr8(eax=addr, edx=byte)
rd8:	movl u_epc, %ecx
	pushl %ebx
	call mem_r8
	popl %ebx
	ret
wr8:	movl u_epc, %ecx
	pushl %ebx
	call mem_w8
	popl %ebx
	ret

# LWL/LDL: reg bytes from the top down take mem[addr], mem[addr+1], ...
#          until the word/doubleword boundary.
# LWR/LDR: reg bytes from the bottom up take mem[addr], mem[addr-1], ...
#          down to the boundary.  Stores mirror this.
	.globl op_lwl, op_lwr, op_ldl, op_ldr, op_swl, op_swr, op_sdl, op_sdr
op_lwl:
	UPROLOGUE
	andl $3, %ecx
	movl $3, %edi
	subl %ecx, %edi			# bytes - 1
	call guard_r0			# also u_i = 0
1:	movl %ebx, %eax
	call rd8
	movl $3, %edx			# reg byte 3 - i
	subl u_i, %edx
	movb %al, (%esi,%edx)
	incl u_i
	incl %ebx
	decl %edi
	jns 1b
	movl (%esi), %eax		# LWL always sign-extends the word
	cltd
	movl %edx, 4(%esi)
	call guard_r0_end
	UEPILOGUE

	.bss
u_i:	.space 4
	.text

op_lwr:
	UPROLOGUE
	andl $3, %ecx
	movl %ecx, %edi			# k: bytes - 1
	pushl %ecx
	call guard_r0
	movl $0, u_i
1:	movl %ebx, %eax
	call rd8
	movl u_i, %edx
	movb %al, (%esi,%edx)
	incl u_i
	decl %ebx
	decl %edi
	jns 1b
	popl %ecx
	cmpl $3, %ecx			# whole word loaded: sign-extend
	jne 2f
	movl (%esi), %eax
	cltd
	movl %edx, 4(%esi)
2:	call guard_r0_end
	UEPILOGUE

op_ldl:
	UPROLOGUE
	movl $7, %edi
	subl %ecx, %edi
	call guard_r0
	movl $0, u_i
1:	movl %ebx, %eax
	call rd8
	movl $7, %edx
	subl u_i, %edx
	movb %al, (%esi,%edx)
	incl u_i
	incl %ebx
	decl %edi
	jns 1b
	call guard_r0_end
	movl %esi, %eax			# loaded 64 bits: tag the high word
	subl $gpr, %eax			# (not for r0, which went to a scratch slot)
	cmpl $32*8, %eax
	jae 7f
	shrl $3, %eax
	call gpr_tag_set
7:
	UEPILOGUE

op_ldr:
	UPROLOGUE
	movl %ecx, %edi
	call guard_r0
	movl $0, u_i
1:	movl %ebx, %eax
	call rd8
	movl u_i, %edx
	movb %al, (%esi,%edx)
	incl u_i
	decl %ebx
	decl %edi
	jns 1b
	call guard_r0_end
	movl %esi, %eax			# loaded 64 bits: tag the high word
	subl $gpr, %eax			# (not for r0, which went to a scratch slot)
	cmpl $32*8, %eax
	jae 7f
	shrl $3, %eax
	call gpr_tag_set
7:
	UEPILOGUE

op_swl:
	UPROLOGUE
	andl $3, %ecx
	movl $3, %edi
	subl %ecx, %edi
	movl $0, u_i
1:	movl $3, %edx
	subl u_i, %edx
	movzbl (%esi,%edx), %edx
	movl %ebx, %eax
	call wr8
	incl u_i
	incl %ebx
	decl %edi
	jns 1b
	UEPILOGUE

op_swr:
	UPROLOGUE
	andl $3, %ecx
	movl %ecx, %edi
	movl $0, u_i
1:	movl u_i, %edx
	movzbl (%esi,%edx), %edx
	movl %ebx, %eax
	call wr8
	incl u_i
	decl %ebx
	decl %edi
	jns 1b
	UEPILOGUE

op_sdl:
	UPROLOGUE
	movl $7, %edi
	subl %ecx, %edi
	movl $0, u_i
1:	movl $7, %edx
	subl u_i, %edx
	movzbl (%esi,%edx), %edx
	movl %ebx, %eax
	call wr8
	incl u_i
	incl %ebx
	decl %edi
	jns 1b
	UEPILOGUE

op_sdr:
	UPROLOGUE
	movl %ecx, %edi
	movl $0, u_i
1:	movl u_i, %edx
	movzbl (%esi,%edx), %edx
	movl %ebx, %eax
	call wr8
	incl u_i
	decl %ebx
	decl %edi
	jns 1b
	UEPILOGUE

# loads into r0 go to a scratch register instead
	.bss
	.balign 8
r0_scratch:	.space 8
	.text
guard_r0:
	movl $0, u_i
	cmpl $gpr, %esi
	jne 1f
	movl $r0_scratch, %esi
1:	ret
guard_r0_end:
	movl $0, gpr
	movl $0, gpr+4
	ret

# ------------------------------------------------------------------ COP1 control

	.globl op_cfc1, op_ctc1
op_cfc1:
	FIELD_RT %ecx
	shrl $11, %eax
	andl $31, %eax
	cmpl $31, %eax
	je 1f
	movl $0x00000B00, %eax		# FCR0: implementation/revision
	testl %eax, %eax
	jmp 2f
1:	movl fcr31, %eax
2:	testl %ecx, %ecx
	jz 3f
	cltd
	movl %eax, gpr(,%ecx,8)
	movl %edx, gpr+4(,%ecx,8)
3:	ret

op_ctc1:
	FIELD_RT %ecx
	shrl $11, %eax
	andl $31, %eax
	cmpl $31, %eax
	jne 1f
	movl gpr(,%ecx,8), %eax
	movl %eax, fcr31
	andl $3, %eax			# rounding mode -> x87 control word
	movl fpu_rc_of_rm(,%eax,4), %eax
	movl %eax, fpu_cw
	andl $~0x300, %eax		# single-precision twin (opt.s FPU cache)
	movl %eax, fpu_cw_s
	fldcw fpu_cw
1:	ret

# op_cop2(eax=insn, edx=epc) -- COP2 and LWC2/LDC2/SWC2/SDC2.  The N64 has
# no coprocessor 2, but the VR4300 decodes the instructions: Coprocessor
# Unusable (Cause.CE = 2) while Status.CU2 is clear; otherwise MTC2, DMTC2
# and CTC2 fill a 64-bit latch that MFC2/CFC2 (sign-extended low word) and
# DMFC2 read back, and everything else is a Reserved Instruction.
	.globl op_cop2
op_cop2:
	testl $0x40000000, cop0+12*4
	jnz 1f
	movl cop0+13*4, %eax
	andl $~0x30000000, %eax
	orl $0x20000000, %eax
	movl %eax, cop0+13*4
	movl $11, %eax
	jmp cpu_exception
1:	movl %eax, %ecx
	shrl $26, %ecx
	cmpl $0x12, %ecx
	jne op_reserved
	movl %eax, %ecx
	shrl $21, %ecx
	andl $31, %ecx			# rs: the operation
	pushl %ebx
	movl %eax, %ebx
	shrl $16, %ebx
	andl $31, %ebx			# rt
	testl %ecx, %ecx
	je 2f
	cmpl $2, %ecx
	je 2f
	cmpl $1, %ecx
	je 3f
	cmpl $4, %ecx
	je 4f
	cmpl $5, %ecx
	je 4f
	cmpl $6, %ecx
	je 4f
	popl %ebx
	jmp op_reserved
2:	testl %ebx, %ebx		# MFC2 / CFC2
	jz 9f
	movl c2_latch, %eax
	cltd
	movl %eax, gpr(,%ebx,8)
	movl %edx, gpr+4(,%ebx,8)
	jmp 9f
3:	testl %ebx, %ebx		# DMFC2
	jz 9f
	movl c2_latch, %eax
	movl %eax, gpr(,%ebx,8)
	movl c2_latch+4, %eax
	movl %eax, gpr+4(,%ebx,8)
	movl %ebx, %eax
	call gpr_tag_set
	jmp 9f
4:	movl %ebx, %eax			# MTC2 / DMTC2 / CTC2
	call gpr_canon
	movl gpr(,%ebx,8), %eax
	movl %eax, c2_latch
	movl gpr+4(,%ebx,8), %eax
	movl %eax, c2_latch+4
9:	popl %ebx
	ret

	.data
	.balign 8
c2_latch:	.long 0, 0
	.text

# ------------------------------------------------------------------ LL/SC

# ll_ea(eax=insn, edx=epc, ecx=alignment mask) -> eax = vaddr, after the
# alignment check (misaligned: AdEL/AdES as ll_exc says, BadVAddr = vaddr)
ll_ea:
	pushl %edx
	pushl %ecx
	FIELD_RS %ecx
	movswl %ax, %eax		# imm16
	addl gpr(,%ecx,8), %eax
	popl %ecx
	popl %edx
	testl %ecx, %eax
	jnz 1f
	ret
1:	movl %eax, cop0+8*4		# BadVAddr
	movl ll_exc, %eax
	jmp cpu_exception

# op_ll(eax=insn, edx=epc) -- LL / LLD: load, set LLbit and LLAddr
	.globl op_ll, op_sc
op_ll:
	pushl %ebx
	pushl %esi
	pushl %edi
	movl %eax, %esi			# insn
	movl %edx, %edi			# epc
	movl $3, %ecx
	testl $0x10000000, %eax		# opcode 0x34: LLD
	jz 1f
	movl $7, %ecx
1:	movl $4, ll_exc			# AdEL
	call ll_ea
	xorl %edx, %edx
	movl %edi, %ecx
	call xlate
	movl %eax, %ebx			# physical address
	shrl $4, %eax
	movl %eax, cop0+17*4		# LLAddr
	movl %esi, %edi
	shrl $16, %edi
	andl $31, %edi			# rt
	movl %ebx, %eax
	call phys_r32
	testl $0x10000000, %esi
	jnz 2f
	testl %edi, %edi		# LL: sign-extended word
	jz 3f
	cltd
	movl %eax, gpr(,%edi,8)
	movl %edx, gpr+4(,%edi,8)
	jmp 3f
2:	pushl %eax			# LLD: high word first
	leal 4(%ebx), %eax
	call phys_r32
	popl %edx
	testl %edi, %edi
	jz 3f
	movl %eax, gpr(,%edi,8)
	movl %edx, gpr+4(,%edi,8)
	movl %edi, %eax
	call gpr_tag_set
3:	movl $1, llbit
	popl %edi
	popl %esi
	popl %ebx
	ret

# op_sc(eax=insn, edx=epc) -- SC / SCD: store only while LLbit is set;
# rt = 1 on success, 0 on failure
op_sc:
	pushl %ebx
	pushl %esi
	pushl %edi
	movl %eax, %esi
	movl %edx, %edi
	movl $3, %ecx
	testl $0x04000000, %eax		# opcode 0x3C: SCD
	jz 1f
	movl $7, %ecx
1:	movl $5, ll_exc			# AdES
	call ll_ea
	movl %esi, %ebx
	shrl $16, %ebx
	andl $31, %ebx			# rt
	cmpl $0, llbit
	je 4f
	movl %eax, %ecx			# vaddr
	pushl %ecx
	movl %ebx, %eax
	call gpr_canon
	popl %eax
	movl gpr(,%ebx,8), %edx
	movl %edi, %ecx
	testl $0x04000000, %esi
	jnz 2f
	call mem_w32
	jmp 3f
2:	pushl %edx			# SCD: mem_w64 takes the high word in w64_hi
	movl gpr+4(,%ebx,8), %edx
	movl %edx, w64_hi
	popl %edx
	call mem_w64
3:	movl $1, %eax
	jmp 5f
4:	xorl %eax, %eax
5:	testl %ebx, %ebx
	jz 6f
	movl %eax, gpr(,%ebx,8)
	movl $0, gpr+4(,%ebx,8)
6:	popl %edi
	popl %esi
	popl %ebx
	ret

	.data
	.globl llbit
llbit:		.long 0
ll_exc:		.long 0
	.text
