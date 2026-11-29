# VR4300 instruction templates for the optn64 dynarec.
#
# tools/genrec.py assembles every template with GNU as (AT&T syntax) and
# turns relocations against the hole symbols below into patch entries
# (copy-and-patch, Xu & Kjolstad, OOPSLA 2021).  Relocations against core
# symbols (gpr, r_hi, vtlb_r, ...) stay as link-time constants; PC-relative
# ones (call helper) are re-patched at emit time.
#
# Baseline target is the Pentium Pro (i686): integer ops, CMOV, x87 with
# FCOMI.  No MMX/SSE in baseline templates.
#
# Holes (32-bit unless used in an 8-bit field):
#   RS RT RD          address of GPR n (low word; +4 = high word)
#   FS FT FD          address of FPR n, 32-bit view   (honours Status.FR)
#   FSD FTD FDD       address of FPR n, 64-bit view
#   SIMM SIMMHI       sign-extended imm16, and its high word (0 / -1)
#   UIMM              zero-extended imm16
#   SA                shift amount
#   LUI LUIHI         imm16 << 16 sign-extended, and high word
#   PC LINK TARGET    this insn's address, PC+8, branch/jump target
#   EPC               PC for exceptions; PC of the branch | 1 in a delay slot
#   INSN              raw instruction word
#   CYC               instructions executed in the block up to this exit
#   ARG0 ARG1         compiler-supplied values for exit templates
#
# Syntax:
#   op NAME TABLE INDEX [kind=K] [dest=rt|rd] [target=rel|abs]
#     ...template...
#   end
#   hop NAME TABLE INDEX HELPER [kind=K] [target=...]   -- calls HELPER(eax=INSN, edx=EPC)
#   tpl NAME ... end                                    -- non-instruction template
# kinds: normal br brl j jr end jx
#   br   conditional branch, template sets bflag; delay slot follows
#   brl  branch likely: delay slot only runs if taken
#   j    unconditional jump to TARGET after delay slot
#   jr   jump to btarget (template stores it) after delay slot
#   end  block ends after this instruction, continue at PC+4
#   jx   block ends, the helper already set pc
# Tables: primary special regimm cop0 cop0co cop1 bc1 cop1S cop1D cop1W cop1L

%prelude
	# eax -> 64-bit dst, sign-extended
	.macro SX dst
	cltd
	movl %eax, \dst
	movl %edx, \dst+4
	.endm

	# effective address RS+SIMM -> eax, host page base -> edx, ZF if slow
	.macro EA table
	movl RS, %eax
	addl $SIMM, %eax
	movl %eax, %edx
	shrl $12, %edx
	movl \table(,%edx,4), %edx
	testl %edx, %edx
	.endm

	# shared tail for HI/LO results: eax=lo edx=hi (32-bit, sign-extend both)
	.macro HILO32
	movl %edx, %ecx
	cltd
	movl %eax, r_lo
	movl %edx, r_lo+4
	movl %ecx, %eax
	cltd
	movl %eax, r_hi
	movl %edx, r_hi+4
	.endm

	# FPU compare: ucomis{s,d} done; al = result for cond c (0..7)
	.macro FCOND c
	.if (\c & 7) == 0
	xorl %eax, %eax
	.elseif (\c & 7) == 1
	setp %al
	.elseif (\c & 7) == 2
	sete %al
	setnp %cl
	andb %cl, %al
	.elseif (\c & 7) == 3
	sete %al
	.elseif (\c & 7) == 4
	setb %al
	setnp %cl
	andb %cl, %al
	.elseif (\c & 7) == 5
	setb %al
	.elseif (\c & 7) == 6
	setbe %al
	setnp %cl
	andb %cl, %al
	.else
	setbe %al
	.endif
	movzbl %al, %eax
	shll $23, %eax
	andl $~0x00800000, fcr31
	orl %eax, fcr31
	.endm

	# x87 rounding-control override: \cw is a core control-word constant
	.macro FRC cw
	fldcw \cw
	.endm
	.macro FRC_RESTORE
	fldcw fpu_cw
	.endm
	.macro FLD_S
	flds FS
	.endm
	.macro FLD_D
	fldl FSD
	.endm
	.macro FIST_W
	fistpl FD
	.endm
	.macro FIST_L
	fistpll FDD
	.endm
%end

# ---------------------------------------------------------------- exits
tpl X_NEXT			# continue at ARG0
	movl $ARG0, pc
	subl $CYC, cyc_left
	ret
end

tpl X_BRANCH			# taken -> TARGET, else ARG0
	cmpb $0, bflag
	je 1f
	movl $TARGET, pc
	subl $CYC, cyc_left
	ret
1:	movl $ARG0, pc
	subl $CYC, cyc_left
	ret
end

tpl X_LIKELY			# not taken: skip delay slot, exit to ARG0
	cmpb $0, bflag
	jne 1f
	movl $ARG0, pc
	subl $CYC, cyc_left
	ret
1:
end

tpl X_JUMP
	movl $TARGET, pc
	subl $CYC, cyc_left
	ret
end

tpl X_JR
	movl btarget, %eax
	movl %eax, pc
	subl $CYC, cyc_left
	ret
end

tpl X_JX			# helper set pc
	subl $CYC, cyc_left
	ret
end

tpl X_CU1			# before a block's first COP1 instruction:
	testl $0x20000000, cop0+12*4	# Status.CU1 clear -> Coprocessor Unusable
	jnz 1f				# (libultra saves FPRs lazily on this trap)
	movl $EPC, %edx
	call op_cop1_unusable
1:
end

tpl X_IDLE			# "b ." with nop delay: burn the rest of the timeslice
	movl $PC, pc
	movl $0, cyc_left
	ret
end

# ---------------------------------------------------------------- ALU imm
op ADDI primary 0x08 dest=rt	# overflow trap not modelled
	movl RS, %eax
	addl $SIMM, %eax
	SX RT
end
op ADDIU primary 0x09 dest=rt
	movl RS, %eax
	addl $SIMM, %eax
	SX RT
end
op SLTI primary 0x0A dest=rt
	movl RS, %eax
	movl RS+4, %edx
	subl $SIMM, %eax
	sbbl $SIMMHI, %edx
	setl %al
	movzbl %al, %eax
	movl %eax, RT
	movl $0, RT+4
end
op SLTIU primary 0x0B dest=rt
	movl RS, %eax
	movl RS+4, %edx
	subl $SIMM, %eax
	sbbl $SIMMHI, %edx
	setb %al
	movzbl %al, %eax
	movl %eax, RT
	movl $0, RT+4
end
op ANDI primary 0x0C dest=rt
	movl RS, %eax
	andl $UIMM, %eax
	movl %eax, RT
	movl $0, RT+4
end
op ORI primary 0x0D dest=rt
	movl RS, %eax
	movl RS+4, %edx
	orl $UIMM, %eax
	movl %eax, RT
	movl %edx, RT+4
end
op XORI primary 0x0E dest=rt
	movl RS, %eax
	movl RS+4, %edx
	xorl $UIMM, %eax
	movl %eax, RT
	movl %edx, RT+4
end
op LUI primary 0x0F dest=rt
	movl $LUI, RT
	movl $LUIHI, RT+4
end
op DADDI primary 0x18 dest=rt
	movl RS, %eax
	movl RS+4, %edx
	addl $SIMM, %eax
	adcl $SIMMHI, %edx
	movl %eax, RT
	movl %edx, RT+4
end
op DADDIU primary 0x19 dest=rt
	movl RS, %eax
	movl RS+4, %edx
	addl $SIMM, %eax
	adcl $SIMMHI, %edx
	movl %eax, RT
	movl %edx, RT+4
end

# ---------------------------------------------------------------- ALU reg
op ADD special 0x20 dest=rd	# overflow trap not modelled
	movl RS, %eax
	addl RT, %eax
	SX RD
end
op ADDU special 0x21 dest=rd
	movl RS, %eax
	addl RT, %eax
	SX RD
end
op SUB special 0x22 dest=rd
	movl RS, %eax
	subl RT, %eax
	SX RD
end
op SUBU special 0x23 dest=rd
	movl RS, %eax
	subl RT, %eax
	SX RD
end
op AND special 0x24 dest=rd
	movl RS, %eax
	movl RS+4, %edx
	andl RT, %eax
	andl RT+4, %edx
	movl %eax, RD
	movl %edx, RD+4
end
op OR special 0x25 dest=rd
	movl RS, %eax
	movl RS+4, %edx
	orl RT, %eax
	orl RT+4, %edx
	movl %eax, RD
	movl %edx, RD+4
end
op XOR special 0x26 dest=rd
	movl RS, %eax
	movl RS+4, %edx
	xorl RT, %eax
	xorl RT+4, %edx
	movl %eax, RD
	movl %edx, RD+4
end
op NOR special 0x27 dest=rd
	movl RS, %eax
	movl RS+4, %edx
	orl RT, %eax
	orl RT+4, %edx
	notl %eax
	notl %edx
	movl %eax, RD
	movl %edx, RD+4
end
op SLT special 0x2A dest=rd
	movl RS, %eax
	movl RS+4, %edx
	subl RT, %eax
	sbbl RT+4, %edx
	setl %al
	movzbl %al, %eax
	movl %eax, RD
	movl $0, RD+4
end
op SLTU special 0x2B dest=rd
	movl RS, %eax
	movl RS+4, %edx
	subl RT, %eax
	sbbl RT+4, %edx
	setb %al
	movzbl %al, %eax
	movl %eax, RD
	movl $0, RD+4
end
op DADD special 0x2C dest=rd
	movl RS, %eax
	movl RS+4, %edx
	addl RT, %eax
	adcl RT+4, %edx
	movl %eax, RD
	movl %edx, RD+4
end
op DADDU special 0x2D dest=rd
	movl RS, %eax
	movl RS+4, %edx
	addl RT, %eax
	adcl RT+4, %edx
	movl %eax, RD
	movl %edx, RD+4
end
op DSUB special 0x2E dest=rd
	movl RS, %eax
	movl RS+4, %edx
	subl RT, %eax
	sbbl RT+4, %edx
	movl %eax, RD
	movl %edx, RD+4
end
op DSUBU special 0x2F dest=rd
	movl RS, %eax
	movl RS+4, %edx
	subl RT, %eax
	sbbl RT+4, %edx
	movl %eax, RD
	movl %edx, RD+4
end

# ---------------------------------------------------------------- shifts
op SLL special 0x00 dest=rd
	movl RT, %eax
	shll $SA, %eax
	SX RD
end
op SRL special 0x02 dest=rd
	movl RT, %eax
	shrl $SA, %eax
	SX RD
end
op SRA special 0x03 dest=rd
	movl RT, %eax
	sarl $SA, %eax
	SX RD
end
op SLLV special 0x04 dest=rd
	movl RS, %ecx
	movl RT, %eax
	shll %cl, %eax
	SX RD
end
op SRLV special 0x06 dest=rd
	movl RS, %ecx
	movl RT, %eax
	shrl %cl, %eax
	SX RD
end
op SRAV special 0x07 dest=rd
	movl RS, %ecx
	movl RT, %eax
	sarl %cl, %eax
	SX RD
end
op DSLLV special 0x14 dest=rd
	movl RS, %ecx
	movl RT, %eax
	movl RT+4, %edx
	shldl %cl, %eax, %edx
	shll %cl, %eax
	testb $32, %cl
	jz 1f
	movl %eax, %edx
	xorl %eax, %eax
1:	movl %eax, RD
	movl %edx, RD+4
end
op DSRLV special 0x16 dest=rd
	movl RS, %ecx
	movl RT, %eax
	movl RT+4, %edx
	shrdl %cl, %edx, %eax
	shrl %cl, %edx
	testb $32, %cl
	jz 1f
	movl %edx, %eax
	xorl %edx, %edx
1:	movl %eax, RD
	movl %edx, RD+4
end
op DSRAV special 0x17 dest=rd
	movl RS, %ecx
	movl RT, %eax
	movl RT+4, %edx
	shrdl %cl, %edx, %eax
	sarl %cl, %edx
	testb $32, %cl
	jz 1f
	movl %edx, %eax
	sarl $31, %edx
1:	movl %eax, RD
	movl %edx, RD+4
end
op DSLL special 0x38 dest=rd
	movl RT, %eax
	movl RT+4, %edx
	shldl $SA, %eax, %edx
	shll $SA, %eax
	movl %eax, RD
	movl %edx, RD+4
end
op DSRL special 0x3A dest=rd
	movl RT, %eax
	movl RT+4, %edx
	shrdl $SA, %edx, %eax
	shrl $SA, %edx
	movl %eax, RD
	movl %edx, RD+4
end
op DSRA special 0x3B dest=rd
	movl RT, %eax
	movl RT+4, %edx
	shrdl $SA, %edx, %eax
	sarl $SA, %edx
	movl %eax, RD
	movl %edx, RD+4
end
op DSLL32 special 0x3C dest=rd
	movl RT, %eax
	shll $SA, %eax
	movl $0, RD
	movl %eax, RD+4
end
op DSRL32 special 0x3E dest=rd
	movl RT+4, %eax
	shrl $SA, %eax
	movl %eax, RD
	movl $0, RD+4
end
op DSRA32 special 0x3F dest=rd
	movl RT+4, %eax
	sarl $SA, %eax
	SX RD
end

# ---------------------------------------------------------------- mul/div
op MFHI special 0x10 dest=rd
	movl r_hi, %eax
	movl r_hi+4, %edx
	movl %eax, RD
	movl %edx, RD+4
end
op MTHI special 0x11
	movl RS, %eax
	movl RS+4, %edx
	movl %eax, r_hi
	movl %edx, r_hi+4
end
op MFLO special 0x12 dest=rd
	movl r_lo, %eax
	movl r_lo+4, %edx
	movl %eax, RD
	movl %edx, RD+4
end
op MTLO special 0x13
	movl RS, %eax
	movl RS+4, %edx
	movl %eax, r_lo
	movl %edx, r_lo+4
end
op MULT special 0x18
	movl RS, %eax
	imull RT
	HILO32
end
op MULTU special 0x19
	movl RS, %eax
	mull RT
	HILO32
end
op DIV special 0x1A
	movl RT, %ecx
	movl RS, %eax
	testl %ecx, %ecx
	jz 1f
	cmpl $-1, %ecx
	jne 2f
	cmpl $0x80000000, %eax
	jne 2f
	xorl %edx, %edx			# INT_MIN / -1: lo = INT_MIN, hi = 0
	jmp 3f
2:	cltd
	idivl %ecx
	jmp 3f
1:	movl %eax, %edx			# x / 0: lo = x < 0 ? 1 : -1, hi = x
	sarl $31, %eax
	addl %eax, %eax
	notl %eax
3:	HILO32
end
op DIVU special 0x1B
	movl RT, %ecx
	movl RS, %eax
	testl %ecx, %ecx
	jz 1f
	xorl %edx, %edx
	divl %ecx
	jmp 3f
1:	movl %eax, %edx			# x / 0: lo = -1, hi = x
	movl $-1, %eax
3:	HILO32
end
hop DMULT special 0x1C op_dmult
hop DMULTU special 0x1D op_dmultu
hop DDIV special 0x1E op_ddiv
hop DDIVU special 0x1F op_ddivu

# ---------------------------------------------------------------- jumps/branches
op J primary 0x02 kind=j target=abs
end
op JAL primary 0x03 kind=j target=abs
	movl $LINK, %eax
	SX gpr+31*8
end
op JR special 0x08 kind=jr
	movl RS, %eax
	movl %eax, btarget
end
op JALR special 0x09 kind=jr	# link written after reading rs (rs == rd is undefined)
	movl RS, %eax
	movl %eax, btarget
	movl $LINK, %eax
	SX RD
	movl $0, gpr
	movl $0, gpr+4
end
op BEQ primary 0x04 kind=br target=rel
	movl RS, %eax
	movl RS+4, %edx
	xorl RT, %eax
	xorl RT+4, %edx
	orl %edx, %eax
	sete bflag
end
op BNE primary 0x05 kind=br target=rel
	movl RS, %eax
	movl RS+4, %edx
	xorl RT, %eax
	xorl RT+4, %edx
	orl %edx, %eax
	setne bflag
end
op BLEZ primary 0x06 kind=br target=rel
	movl RS, %eax
	movl RS+4, %edx
	subl $1, %eax
	sbbl $0, %edx
	setl bflag			# rs - 1 < 0  <=>  rs <= 0  (rs != INT64_MIN)
end
op BGTZ primary 0x07 kind=br target=rel
	movl RS, %eax
	movl RS+4, %edx
	subl $1, %eax
	sbbl $0, %edx
	setge bflag
end
op BEQL primary 0x14 kind=brl target=rel
	movl RS, %eax
	movl RS+4, %edx
	xorl RT, %eax
	xorl RT+4, %edx
	orl %edx, %eax
	sete bflag
end
op BNEL primary 0x15 kind=brl target=rel
	movl RS, %eax
	movl RS+4, %edx
	xorl RT, %eax
	xorl RT+4, %edx
	orl %edx, %eax
	setne bflag
end
op BLEZL primary 0x16 kind=brl target=rel
	movl RS, %eax
	movl RS+4, %edx
	subl $1, %eax
	sbbl $0, %edx
	setl bflag
end
op BGTZL primary 0x17 kind=brl target=rel
	movl RS, %eax
	movl RS+4, %edx
	subl $1, %eax
	sbbl $0, %edx
	setge bflag
end
op BLTZ regimm 0x00 kind=br target=rel
	cmpl $0, RS+4
	setl bflag
end
op BGEZ regimm 0x01 kind=br target=rel
	cmpl $0, RS+4
	setge bflag
end
op BLTZL regimm 0x02 kind=brl target=rel
	cmpl $0, RS+4
	setl bflag
end
op BGEZL regimm 0x03 kind=brl target=rel
	cmpl $0, RS+4
	setge bflag
end
op BLTZAL regimm 0x10 kind=br target=rel
	cmpl $0, RS+4
	setl bflag
	movl $LINK, %eax
	SX gpr+31*8
end
op BGEZAL regimm 0x11 kind=br target=rel
	cmpl $0, RS+4
	setge bflag
	movl $LINK, %eax
	SX gpr+31*8
end
op BLTZALL regimm 0x12 kind=brl target=rel
	cmpl $0, RS+4
	setl bflag
	movl $LINK, %eax
	SX gpr+31*8
end
op BGEZALL regimm 0x13 kind=brl target=rel
	cmpl $0, RS+4
	setge bflag
	movl $LINK, %eax
	SX gpr+31*8
end

# ---------------------------------------------------------------- loads
op LB primary 0x20 dest=rt
	EA vtlb_r
	jz 1f
	xorl $3, %eax
	movsbl (%edx,%eax), %eax
	jmp 2f
1:	movl $EPC, %ecx
	call mem_r8
	movsbl %al, %eax
2:	SX RT
end
op LBU primary 0x24 dest=rt
	EA vtlb_r
	jz 1f
	xorl $3, %eax
	movzbl (%edx,%eax), %eax
	jmp 2f
1:	movl $EPC, %ecx
	call mem_r8
	movzbl %al, %eax
2:	movl %eax, RT
	movl $0, RT+4
end
op LH primary 0x21 dest=rt
	EA vtlb_r
	jz 1f
	xorl $2, %eax
	movswl (%edx,%eax), %eax
	jmp 2f
1:	movl $EPC, %ecx
	call mem_r16
	movswl %ax, %eax
2:	SX RT
end
op LHU primary 0x25 dest=rt
	EA vtlb_r
	jz 1f
	xorl $2, %eax
	movzwl (%edx,%eax), %eax
	jmp 2f
1:	movl $EPC, %ecx
	call mem_r16
	movzwl %ax, %eax
2:	movl %eax, RT
	movl $0, RT+4
end
op LW primary 0x23 dest=rt
	EA vtlb_r
	jz 1f
	movl (%edx,%eax), %eax
	jmp 2f
1:	movl $EPC, %ecx
	call mem_r32
2:	SX RT
end
op LWU primary 0x27 dest=rt
	EA vtlb_r
	jz 1f
	movl (%edx,%eax), %eax
	jmp 2f
1:	movl $EPC, %ecx
	call mem_r32
2:	movl %eax, RT
	movl $0, RT+4
end
op LD primary 0x37 dest=rt
	EA vtlb_r
	jz 1f
	movl 4(%edx,%eax), %ecx		# guest word at +4 is the low half
	movl (%edx,%eax), %edx
	movl %ecx, %eax
	jmp 2f
1:	movl $EPC, %ecx
	call mem_r64
2:	movl %eax, RT
	movl %edx, RT+4
end
op LL primary 0x30 dest=rt	# no LLbit: SC always succeeds (single core)
	EA vtlb_r
	jz 1f
	movl (%edx,%eax), %eax
	jmp 2f
1:	movl $EPC, %ecx
	call mem_r32
2:	SX RT
end
hop LWL primary 0x22 op_lwl
hop LWR primary 0x26 op_lwr
hop LDL primary 0x1A op_ldl
hop LDR primary 0x1B op_ldr

# ---------------------------------------------------------------- stores
op SB primary 0x28
	EA vtlb_w
	jz 1f
	xorl $3, %eax
	movb RT, %cl
	movb %cl, (%edx,%eax)
	jmp 2f
1:	movl RT, %edx
	movl $EPC, %ecx
	call mem_w8
2:
end
op SH primary 0x29
	EA vtlb_w
	jz 1f
	xorl $2, %eax
	movw RT, %cx
	movw %cx, (%edx,%eax)
	jmp 2f
1:	movl RT, %edx
	movl $EPC, %ecx
	call mem_w16
2:
end
op SW primary 0x2B
	EA vtlb_w
	jz 1f
	movl RT, %ecx
	movl %ecx, (%edx,%eax)
	jmp 2f
1:	movl RT, %edx
	movl $EPC, %ecx
	call mem_w32
2:
end
op SC primary 0x38
	EA vtlb_w
	jz 1f
	movl RT, %ecx
	movl %ecx, (%edx,%eax)
	jmp 2f
1:	movl RT, %edx
	movl $EPC, %ecx
	call mem_w32
2:	movl $1, RT
	movl $0, RT+4
end
op SD primary 0x3F
	EA vtlb_w
	jz 1f
	movl RT+4, %ecx
	movl %ecx, (%edx,%eax)
	movl RT, %ecx
	movl %ecx, 4(%edx,%eax)
	jmp 2f
1:	pushl RT+4
	movl RT, %edx
	movl $EPC, %ecx
	call mem_w64			# eax=addr edx=lo [esp+4]=hi ecx=epc
	addl $4, %esp
2:
end
hop SWL primary 0x2A op_swl
hop SWR primary 0x2E op_swr
hop SDL primary 0x2C op_sdl
hop SDR primary 0x2D op_sdr

# ---------------------------------------------------------------- misc
op CACHE primary 0x2F		# block invalidation comes from write tracking
end
op SYNC special 0x0F
end
hop SYSCALL special 0x0C op_syscall kind=jx
hop BREAK special 0x0D op_break kind=jx
hop TGE special 0x30 op_trap
hop TGEU special 0x31 op_trap
hop TLT special 0x32 op_trap
hop TLTU special 0x33 op_trap
hop TEQ special 0x34 op_trap
hop TNE special 0x36 op_trap
hop TGEI regimm 0x08 op_trap
hop TGEIU regimm 0x09 op_trap
hop TLTI regimm 0x0A op_trap
hop TLTIU regimm 0x0B op_trap
hop TEQI regimm 0x0C op_trap
hop TNEI regimm 0x0E op_trap

# ---------------------------------------------------------------- COP0
hop MFC0 cop0 0x00 op_mfc0
hop DMFC0 cop0 0x01 op_mfc0
hop MTC0 cop0 0x04 op_mtc0 kind=end
hop DMTC0 cop0 0x05 op_mtc0 kind=end
hop TLBR cop0co 0x01 op_tlbr
hop TLBWI cop0co 0x02 op_tlbwi kind=end
hop TLBWR cop0co 0x06 op_tlbwr kind=end
hop TLBP cop0co 0x08 op_tlbp
hop ERET cop0co 0x18 op_eret kind=jx

# ---------------------------------------------------------------- COP1 moves
op MFC1 cop1 0x00 dest=rt
	movl FS, %eax
	SX RT
end
op DMFC1 cop1 0x01 dest=rt
	movl FSD, %eax
	movl FSD+4, %edx
	movl %eax, RT
	movl %edx, RT+4
end
hop CFC1 cop1 0x02 op_cfc1
op MTC1 cop1 0x04
	movl RT, %eax
	movl %eax, FS
end
op DMTC1 cop1 0x05
	movl RT, %eax
	movl RT+4, %edx
	movl %eax, FSD
	movl %edx, FSD+4
end
hop CTC1 cop1 0x06 op_ctc1
op BC1F bc1 0x00 kind=br target=rel
	testl $0x00800000, fcr31
	sete bflag
end
op BC1T bc1 0x01 kind=br target=rel
	testl $0x00800000, fcr31
	setne bflag
end
op BC1FL bc1 0x02 kind=brl target=rel
	testl $0x00800000, fcr31
	sete bflag
end
op BC1TL bc1 0x03 kind=brl target=rel
	testl $0x00800000, fcr31
	setne bflag
end

# ---------------------------------------------------------------- COP1 load/store
op LWC1 primary 0x31
	EA vtlb_r
	jz 1f
	movl (%edx,%eax), %eax
	jmp 2f
1:	movl $EPC, %ecx
	call mem_r32
2:	movl %eax, FT
end
op LDC1 primary 0x35
	EA vtlb_r
	jz 1f
	movl 4(%edx,%eax), %ecx
	movl (%edx,%eax), %edx
	movl %ecx, %eax
	jmp 2f
1:	movl $EPC, %ecx
	call mem_r64
2:	movl %eax, FTD
	movl %edx, FTD+4
end
op SWC1 primary 0x39
	EA vtlb_w
	jz 1f
	movl FT, %ecx
	movl %ecx, (%edx,%eax)
	jmp 2f
1:	movl FT, %edx
	movl $EPC, %ecx
	call mem_w32
2:
end
op SDC1 primary 0x3D
	EA vtlb_w
	jz 1f
	movl FTD+4, %ecx
	movl %ecx, (%edx,%eax)
	movl FTD, %ecx
	movl %ecx, 4(%edx,%eax)
	jmp 2f
1:	pushl FTD+4
	movl FTD, %edx
	movl $EPC, %ecx
	call mem_w64
	addl $4, %esp
2:
end

# ---------------------------------------------------------------- COP1 arithmetic
# Baseline is x87 (Pentium Pro).  The control word keeps precision at 53
# bits and rounding = FCR31.RM (fpu_cw, kept by op_ctc1).  Single ops are
# computed at double precision and rounded once more on store; for + - * /
# and sqrt that double rounding is innocuous (S. A. Figueroa, "When is
# Double Rounding Innocuous?", ACM SIGNUM Newsletter 30(3), 1995,
# https://doi.org/10.1145/221332.221334).  The x87 stack is empty between
# instructions.
#
# %for VAR in a b c ... %end repeats its body with $VAR substituted; the
# INDEX field may be an expression.

op ADD.S cop1S 0x00
	flds FS
	fadds FT
	fstps FD
end
op SUB.S cop1S 0x01
	flds FS
	fsubs FT
	fstps FD
end
op MUL.S cop1S 0x02
	flds FS
	fmuls FT
	fstps FD
end
op DIV.S cop1S 0x03
	flds FS
	fdivs FT
	fstps FD
end
op SQRT.S cop1S 0x04
	flds FS
	fsqrt
	fstps FD
end
op ADD.D cop1D 0x00
	fldl FSD
	faddl FTD
	fstpl FDD
end
op SUB.D cop1D 0x01
	fldl FSD
	fsubl FTD
	fstpl FDD
end
op MUL.D cop1D 0x02
	fldl FSD
	fmull FTD
	fstpl FDD
end
op DIV.D cop1D 0x03
	fldl FSD
	fdivl FTD
	fstpl FDD
end
op SQRT.D cop1D 0x04
	fldl FSD
	fsqrt
	fstpl FDD
end

# ABS/NEG/MOV are bit operations (no FPU, NaN payloads kept)
op ABS.S cop1S 0x05
	movl FS, %eax
	andl $0x7FFFFFFF, %eax
	movl %eax, FD
end
op NEG.S cop1S 0x07
	movl FS, %eax
	xorl $0x80000000, %eax
	movl %eax, FD
end
op MOV.S cop1S 0x06
	movl FS, %eax
	movl %eax, FD
end
op ABS.D cop1D 0x05
	movl FSD, %eax
	movl FSD+4, %edx
	andl $0x7FFFFFFF, %edx
	movl %eax, FDD
	movl %edx, FDD+4
end
op NEG.D cop1D 0x07
	movl FSD, %eax
	movl FSD+4, %edx
	xorl $0x80000000, %edx
	movl %eax, FDD
	movl %edx, FDD+4
end
op MOV.D cop1D 0x06
	movl FSD, %eax
	movl FSD+4, %edx
	movl %eax, FDD
	movl %edx, FDD+4
end

# conversions between formats
op CVT.D.S cop1S 0x21
	flds FS
	fstpl FDD
end
op CVT.S.D cop1D 0x20
	fldl FSD
	fstps FD
end
op CVT.S.W cop1W 0x20
	fildl FS
	fstps FD
end
op CVT.D.W cop1W 0x21
	fildl FS
	fstpl FDD
end
op CVT.S.L cop1L 0x20
	fildll FSD
	fstps FD
end
op CVT.D.L cop1L 0x21
	fildll FSD
	fstpl FDD
end

# float -> integer: CVT uses the current mode, the others force one
%for F in S D
%for W in W L
op CVT.$W.$F cop1$F 0x24+('$W'=='L')
	FLD_$F
	FIST_$W
end
op ROUND.$W.$F cop1$F 0x0C-4*('$W'=='L')
	FRC fpu_cw_near
	FLD_$F
	FIST_$W
	FRC_RESTORE
end
op TRUNC.$W.$F cop1$F 0x0D-4*('$W'=='L')
	FRC fpu_cw_trunc
	FLD_$F
	FIST_$W
	FRC_RESTORE
end
op CEIL.$W.$F cop1$F 0x0E-4*('$W'=='L')
	FRC fpu_cw_ceil
	FLD_$F
	FIST_$W
	FRC_RESTORE
end
op FLOOR.$W.$F cop1$F 0x0F-4*('$W'=='L')
	FRC fpu_cw_floor
	FLD_$F
	FIST_$W
	FRC_RESTORE
end
%end
%end

# compares: fucomip sets ZF/PF/CF exactly like ucomiss (PF = unordered)
%for C in 0 1 2 3 4 5 6 7 8 9 10 11 12 13 14 15
op C.$C.S cop1S 0x30+$C
	flds FT
	flds FS
	fucomip %st(1), %st
	fstp %st(0)
	FCOND $C
end
op C.$C.D cop1D 0x30+$C
	fldl FTD
	fldl FSD
	fucomip %st(1), %st
	fstp %st(0)
	FCOND $C
end
%end

# ---------------------------------------------------------------- reserved
hop RESERVED primary -1 op_reserved kind=jx
