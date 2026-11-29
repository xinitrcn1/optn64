# VR4300 instruction templates for the optn64 dynarec.
#
# tools/genrec.py assembles every template with GNU as (AT&T syntax) and
# turns relocations against the hole symbols below into patch entries
# (copy-and-patch, Xu & Kjolstad, OOPSLA 2021).  Relocations against core
# symbols (gpr, r_hi, vtlb_r, ...) stay link-time constants; calls to core
# helpers are routed through generated thunks that leave guest registers
# and the guest stack alone (see docs/cpu.md).
#
# Target: Pentium Pro (i686) -- integer ops, CMOV, x87 with FCOMI.  No MMX/SSE.
#
# Register model
#   Guest $sp (r29) lives in %esp and $fp (r30) in %ebp while compiled code
#   runs; every other GPR lives in memory (gpr[]).  The generator builds a
#   variant of each template for every binding of RS/RT/RD to memory, %esp
#   or %ebp, so "movl RS, %eax" becomes "movl %esp, %eax" when rs = 29.
#   RDRAM is identity-mapped at 0x80000000, so a KSEG0 address in %esp is a
#   valid host pointer to the same word (word-native layout).
#
# Lazy high words
#   32-bit operations write only the low word.  A 64-bit producer writes low,
#   high, and a tag (= low).  A 64-bit consumer takes the stored high word if
#   the tag still equals the low word, else the sign extension of the low
#   word (GETHI).  Comparisons and 32-bit ops use the low word only, which is
#   exact for sign-extended values.
#
# Holes (32-bit unless used in an 8-bit field):
#   RS RT RD          low word of GPR n (memory, or %esp / %ebp by variant)
#   RSH RTH RDH       address of the stored high word
#   RST RTT RDT       address of the high-word tag
#   FS FT FD          address of FPR n, 32-bit view   (honours Status.FR)
#   FSD FTD FDD       address of FPR n, 64-bit view
#   SIMM SIMMHI       sign-extended imm16, and its high word (0 / -1)
#   SIMMB SIMMH       SIMM ^ 3 and SIMM ^ 2 (byte / halfword offsets from an
#                     8-aligned base in word-native memory)
#   UIMM              zero-extended imm16
#   SA                shift amount
#   LUI               imm16 << 16
#   PC LINK TARGET    this insn's address, PC+8, branch/jump target
#   EPC               PC for exceptions; PC of the branch | 1 in a delay slot
#   INSN              raw instruction word
#   CYC               instructions charged at this exit
#   ARG0 ARG1         compiler-supplied values
#   J0 J1             PC-relative: jump to another place in the same unit
#
# Syntax:
#   op NAME TABLE INDEX [kind=K] [dest=rt|rd] [target=rel|abs]
#     ...template...
#   end
#   alt NAME if COND[,COND...]      -- specialised template for the op above;
#     ...                              the first alt whose conditions all
#   end                                hold is used.  CONDs: rs=rt rs=rd
#                                      rt=rd rs=0 rt=0 imm=0 sa=0 rs=sp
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
	# profile builds: count executions of this exit (tools/jitprof.py)
	.macro PROF
	.ifdef PROFILE
	incl PROFC
	.endif
	.endm

	# leave compiled code: spill $sp/$fp, back to the dispatcher
	.macro EXIT
	movl %esp, gpr+29*8
	movl %ebp, gpr+30*8
	movl host_sp, %esp
	ret
	.endm

	# 64-bit result in edx:eax to a register
	.macro W64 lo, hi, tag
	movl %eax, \lo
	movl %edx, \hi
	movl %eax, \tag
	.endm

	# high word of a register -> \dst (not %ecx; clobbers %ecx and flags)
	.macro GETHI lo, hi, tag, dst
	movl \lo, \dst
	sarl $31, \dst
	movl \lo, %ecx
	cmpl \tag, %ecx
	jne .Lgethi\@			# (P5: no cmov)
	movl \hi, \dst
.Lgethi\@:
	.endm

	# effective address base+SIMM -> eax, page entry -> edx; ZF clear: slow
	.macro EA base, table
	movl \base, %eax
	addl $SIMM, %eax
	movl %eax, %edx
	shrl $12, %edx
	movl \table(,%edx,4), %edx
	testb $1, %dl
	.endm

	# HI/LO from a 32-bit multiply/divide: eax=lo edx=hi, both sign-extended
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

	# FPU compare: flags set (fucomp/fnstsw/sahf); al = result for cond c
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
	.ifdef HLE			# HLE compiled code runs at single precision
	fldcw fpu_cw_s
	.else
	fldcw fpu_cw
	.endif
	.endm
	# double-precision arithmetic: 53-bit precision around it (HLE)
	.macro D_ON
	.ifdef HLE
	fldcw fpu_cw
	.endif
	.endm
	.macro D_OFF
	.ifdef HLE
	fldcw fpu_cw_s
	.endif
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

# ---------------------------------------------------------------- block exits (single blocks)
tpl X_NEXT			# continue at ARG0
	PROF
	movl $ARG0, pc
	subl $CYC, cyc_left
	EXIT
end

tpl X_BRANCH			# taken -> TARGET, else ARG0
	PROF
	subl $CYC, cyc_left
	cmpb $0, bflag
	je 1f
	movl $TARGET, pc
	EXIT
1:	movl $ARG0, pc
	EXIT
end

tpl X_LIKELY			# not taken: skip delay slot, exit to ARG0
	cmpb $0, bflag
	jne 1f
	PROF
	movl $ARG0, pc
	subl $CYC, cyc_left
	EXIT
1:
end

tpl X_JUMP
	PROF
	movl $TARGET, pc
	subl $CYC, cyc_left
	EXIT
end

tpl X_JR
	PROF
	movl btarget, %eax
	movl %eax, pc
	subl $CYC, cyc_left
	EXIT
end

tpl X_EAXEXIT			# leave at the address in %eax (opt.s register jumps)
	movl %eax, pc
	EXIT
end

tpl X_PCEXIT			# yield of a unit edge (opt.s): leave at ARG0
	movl $ARG0, pc
	EXIT
end

tpl X_JX			# helper set pc
	PROF
	subl $CYC, cyc_left
	EXIT
end

tpl X_CU1			# before a unit's first COP1 instruction:
	testl $0x20000000, cop0+12*4	# Status.CU1 clear -> Coprocessor Unusable
	jnz 1f				# (libultra saves FPRs lazily on this trap)
	movl $EPC, %edx
	call op_cop1_unusable
1:
end

tpl X_IDLE			# "b ." with nop delay: burn the rest of the timeslice
	movl $PC, pc
	movl $0, cyc_left
	EXIT
end

# ---------------------------------------------------------------- unit glue
# A unit is one discovered function; its blocks jump to each other directly.

tpl U_GOTO			# successor in this unit: charge, continue or yield
	PROF
	subl $CYC, cyc_left
	jle 1f
	jmp J0
1:	movl $ARG0, pc
	EXIT
end

tpl U_IFNOT			# not taken (bflag == 0) -> J0
	cmpb $0, bflag
	je J0
end

tpl U_FAR			# constant target outside the unit (ARG0), ARG1 = &blk_tab[phys]
	PROF
	subl $CYC, cyc_left
	jle 1f
	movl ARG1, %ecx
	testl %ecx, %ecx
	jz 1f
	cmpl $ARG0, -4(%ecx)
	jne 1f
	jmp *%ecx
1:	movl $ARG0, pc
	EXIT
end

tpl U_SLOW			# constant target not in RDRAM/KSEG0: dispatcher
	PROF
	subl $CYC, cyc_left
	movl $ARG0, pc
	EXIT
end

tpl U_JR			# register target (btarget): inline lookup
	PROF
	subl $CYC, cyc_left
	movl btarget, %eax
	jle 1f
	testb $3, %al			# misaligned: the dispatcher raises AdEL
	jnz 1f
	leal 0x80000000(%eax), %edx	# KSEG0 -> physical
	cmpl $0x00800000, %edx
	jae 1f
	movl blk_tab(%edx), %ecx
	testl %ecx, %ecx
	jz 1f
	cmpl %eax, -4(%ecx)
	jne 1f
	jmp *%ecx
1:	movl %eax, pc
	EXIT
end

# ---------------------------------------------------------------- fused sequences
# Emitted by the unit compiler (unit.s, try_fuse) for multi-instruction
# patterns; ARG0..ARG3 are filled by the matcher.

tpl F_SUBSP			# part of a fused prologue
	subl $ARG0, %esp
end
tpl F_ADDSP			# part of a fused epilogue
	addl $ARG0, %esp
end
tpl F_PUSHM			# sw rX, off($sp) as a push of gpr[x] (memory to memory)
	pushl ARG0
end
tpl F_PUSHFP
	pushl %ebp
end
tpl F_PUSH0
	pushl $0
end
tpl F_POPM			# lw rX, off($sp) as a pop into gpr[x]
	popl ARG0
end
tpl F_POPFP
	popl %ebp
end
tpl F_LIM			# lui+addiu / lui+ori: gpr <- 32-bit constant
	movl $ARG0, ARG1
end
# lui r, hi + access at lo(r), constant KSEG0 RDRAM address (identity-mapped):
# ARG0 = host address (byte/half already ^3/^2), ARG1 = &gpr[rt]
tpl F_LW
	movl ARG0, %eax
	movl %eax, ARG1
end
tpl F_LH
	movswl ARG0, %eax
	movl %eax, ARG1
end
tpl F_LHU
	movzwl ARG0, %eax
	movl %eax, ARG1
end
tpl F_LB
	movsbl ARG0, %eax
	movl %eax, ARG1
end
tpl F_LBU
	movzbl ARG0, %eax
	movl %eax, ARG1
end
# stores: ARG2 = &vtlb_w[page]; a page holding code takes the tracked slow
# path with ARG3 = guest address
tpl F_SW
	movl ARG1, %ecx
	testb $1, ARG2
	jnz 1f
	movl %ecx, ARG0
	jmp 2f
1:	movl %ecx, %edx
	movl $ARG3, %eax
	movl $EPC, %ecx
	call mem_w32
2:
end
tpl F_SH
	movl ARG1, %ecx
	testb $1, ARG2
	jnz 1f
	movw %cx, ARG0
	jmp 2f
1:	movl %ecx, %edx
	movl $ARG3, %eax
	movl $EPC, %ecx
	call mem_w16
2:
end
tpl F_SB
	movl ARG1, %ecx
	testb $1, ARG2
	jnz 1f
	movb %cl, ARG0
	jmp 2f
1:	movl %ecx, %edx
	movl $ARG3, %eax
	movl $EPC, %ecx
	call mem_w8
2:
end

# ---------------------------------------------------------------- ALU imm
op ADDI primary 0x08 dest=rt	# overflow trap not modelled
	movl RS, %eax
	addl $SIMM, %eax
	movl %eax, RT
end
alt ADDI if rs=rt
	addl $SIMM, RT
end
op ADDIU primary 0x09 dest=rt
	movl RS, %eax
	addl $SIMM, %eax
	movl %eax, RT
end
alt ADDIU if rs=rt
	addl $SIMM, RT
end
alt ADDIU if rs=0
	movl $SIMM, RT
end
op SLTI primary 0x0A dest=rt
	xorl %eax, %eax
	cmpl $SIMM, RS
	setl %al
	movl %eax, RT
end
op SLTIU primary 0x0B dest=rt
	xorl %eax, %eax
	cmpl $SIMM, RS
	setb %al
	movl %eax, RT
end
op ANDI primary 0x0C dest=rt
	movl RS, %eax
	andl $UIMM, %eax
	movl %eax, RT
end
alt ANDI if rs=rt
	andl $UIMM, RT
end
op ORI primary 0x0D dest=rt
	movl RS, %eax
	orl $UIMM, %eax
	movl %eax, RT
end
alt ORI if rs=rt
	orl $UIMM, RT
end
alt ORI if rs=0
	movl $UIMM, RT
end
op XORI primary 0x0E dest=rt
	movl RS, %eax
	xorl $UIMM, %eax
	movl %eax, RT
end
alt XORI if rs=rt
	xorl $UIMM, RT
end
op LUI primary 0x0F dest=rt
	movl $LUI, RT
end
op DADDI primary 0x18 dest=rt
	GETHI RS, RSH, RST, %edx
	movl RS, %eax
	addl $SIMM, %eax
	adcl $SIMMHI, %edx
	W64 RT, RTH, RTT
end
op DADDIU primary 0x19 dest=rt
	GETHI RS, RSH, RST, %edx
	movl RS, %eax
	addl $SIMM, %eax
	adcl $SIMMHI, %edx
	W64 RT, RTH, RTT
end

# ---------------------------------------------------------------- ALU reg
op ADD special 0x20 dest=rd	# overflow trap not modelled
	movl RS, %eax
	addl RT, %eax
	movl %eax, RD
end
alt ADD if rs=rd
	movl RT, %eax
	addl %eax, RD
end
op ADDU special 0x21 dest=rd
	movl RS, %eax
	addl RT, %eax
	movl %eax, RD
end
alt ADDU if rt=0
	movl RS, %eax
	movl %eax, RD
end
alt ADDU if rs=0
	movl RT, %eax
	movl %eax, RD
end
alt ADDU if rs=rd
	movl RT, %eax
	addl %eax, RD
end
alt ADDU if rt=rd
	movl RS, %eax
	addl %eax, RD
end
op SUB special 0x22 dest=rd
	movl RS, %eax
	subl RT, %eax
	movl %eax, RD
end
op SUBU special 0x23 dest=rd
	movl RS, %eax
	subl RT, %eax
	movl %eax, RD
end
alt SUBU if rs=0
	movl RT, %eax
	negl %eax
	movl %eax, RD
end
alt SUBU if rs=rd
	movl RT, %eax
	subl %eax, RD
end
op AND special 0x24 dest=rd
	movl RS, %eax
	andl RT, %eax
	movl %eax, RD
end
alt AND if rs=rd
	movl RT, %eax
	andl %eax, RD
end
op OR special 0x25 dest=rd
	movl RS, %eax
	orl RT, %eax
	movl %eax, RD
end
alt OR if rt=0
	movl RS, %eax
	movl %eax, RD
end
alt OR if rs=0
	movl RT, %eax
	movl %eax, RD
end
alt OR if rs=rd
	movl RT, %eax
	orl %eax, RD
end
op XOR special 0x26 dest=rd
	movl RS, %eax
	xorl RT, %eax
	movl %eax, RD
end
alt XOR if rs=rd
	movl RT, %eax
	xorl %eax, RD
end
op NOR special 0x27 dest=rd
	movl RS, %eax
	orl RT, %eax
	notl %eax
	movl %eax, RD
end
op SLT special 0x2A dest=rd
	movl RS, %eax
	xorl %edx, %edx
	cmpl RT, %eax
	setl %dl
	movl %edx, RD
end
op SLTU special 0x2B dest=rd
	movl RS, %eax
	xorl %edx, %edx
	cmpl RT, %eax
	setb %dl
	movl %edx, RD
end
op DADD special 0x2C dest=rd
	GETHI RT, RTH, RTT, %edx
	movl %edx, scratch64
	GETHI RS, RSH, RST, %edx
	movl RS, %eax
	addl RT, %eax
	adcl scratch64, %edx
	W64 RD, RDH, RDT
end
op DADDU special 0x2D dest=rd
	GETHI RT, RTH, RTT, %edx
	movl %edx, scratch64
	GETHI RS, RSH, RST, %edx
	movl RS, %eax
	addl RT, %eax
	adcl scratch64, %edx
	W64 RD, RDH, RDT
end
op DSUB special 0x2E dest=rd
	GETHI RT, RTH, RTT, %edx
	movl %edx, scratch64
	GETHI RS, RSH, RST, %edx
	movl RS, %eax
	subl RT, %eax
	sbbl scratch64, %edx
	W64 RD, RDH, RDT
end
op DSUBU special 0x2F dest=rd
	GETHI RT, RTH, RTT, %edx
	movl %edx, scratch64
	GETHI RS, RSH, RST, %edx
	movl RS, %eax
	subl RT, %eax
	sbbl scratch64, %edx
	W64 RD, RDH, RDT
end

# ---------------------------------------------------------------- shifts
op SLL special 0x00 dest=rd
	movl RT, %eax
	shll $SA, %eax
	movl %eax, RD
end
alt SLL if rt=rd,sa=0
end
alt SLL if rt=rd
	shll $SA, RD
end
op SRL special 0x02 dest=rd
	movl RT, %eax
	shrl $SA, %eax
	movl %eax, RD
end
alt SRL if rt=rd
	shrl $SA, RD
end
op SRA special 0x03 dest=rd
	movl RT, %eax
	sarl $SA, %eax
	movl %eax, RD
end
alt SRA if rt=rd
	sarl $SA, RD
end
op SLLV special 0x04 dest=rd
	movl RS, %ecx
	movl RT, %eax
	shll %cl, %eax
	movl %eax, RD
end
op SRLV special 0x06 dest=rd
	movl RS, %ecx
	movl RT, %eax
	shrl %cl, %eax
	movl %eax, RD
end
op SRAV special 0x07 dest=rd
	movl RS, %ecx
	movl RT, %eax
	sarl %cl, %eax
	movl %eax, RD
end
op DSLLV special 0x14 dest=rd
	GETHI RT, RTH, RTT, %edx
	movl RS, %ecx
	movl RT, %eax
	shldl %cl, %eax, %edx
	shll %cl, %eax
	testb $32, %cl
	jz 1f
	movl %eax, %edx
	xorl %eax, %eax
1:	W64 RD, RDH, RDT
end
op DSRLV special 0x16 dest=rd
	GETHI RT, RTH, RTT, %edx
	movl RS, %ecx
	movl RT, %eax
	shrdl %cl, %edx, %eax
	shrl %cl, %edx
	testb $32, %cl
	jz 1f
	movl %edx, %eax
	xorl %edx, %edx
1:	W64 RD, RDH, RDT
end
op DSRAV special 0x17 dest=rd
	GETHI RT, RTH, RTT, %edx
	movl RS, %ecx
	movl RT, %eax
	shrdl %cl, %edx, %eax
	sarl %cl, %edx
	testb $32, %cl
	jz 1f
	movl %edx, %eax
	sarl $31, %edx
1:	W64 RD, RDH, RDT
end
op DSLL special 0x38 dest=rd
	GETHI RT, RTH, RTT, %edx
	movl RT, %eax
	shldl $SA, %eax, %edx
	shll $SA, %eax
	W64 RD, RDH, RDT
end
op DSRL special 0x3A dest=rd
	GETHI RT, RTH, RTT, %edx
	movl RT, %eax
	shrdl $SA, %edx, %eax
	shrl $SA, %edx
	W64 RD, RDH, RDT
end
op DSRA special 0x3B dest=rd
	GETHI RT, RTH, RTT, %edx
	movl RT, %eax
	shrdl $SA, %edx, %eax
	sarl $SA, %edx
	W64 RD, RDH, RDT
end
op DSLL32 special 0x3C dest=rd
	movl RT, %edx
	shll $SA, %edx
	xorl %eax, %eax
	W64 RD, RDH, RDT
end
op DSRL32 special 0x3E dest=rd
	GETHI RT, RTH, RTT, %eax
	shrl $SA, %eax
	xorl %edx, %edx
	W64 RD, RDH, RDT
end
op DSRA32 special 0x3F dest=rd
	GETHI RT, RTH, RTT, %eax
	sarl $SA, %eax
	movl %eax, RD
end

# ---------------------------------------------------------------- mul/div
op MFHI special 0x10 dest=rd
	movl r_hi, %eax
	movl r_hi+4, %edx
	W64 RD, RDH, RDT
end
op MTHI special 0x11
	GETHI RS, RSH, RST, %edx
	movl RS, %eax
	movl %eax, r_hi
	movl %edx, r_hi+4
end
op MFLO special 0x12 dest=rd
	movl r_lo, %eax
	movl r_lo+4, %edx
	W64 RD, RDH, RDT
end
op MTLO special 0x13
	GETHI RS, RSH, RST, %edx
	movl RS, %eax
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
	movl $LINK, gpr+31*8
end
op JR special 0x08 kind=jr
	movl RS, %eax
	movl %eax, btarget
end
op JALR special 0x09 kind=jr	# link written after reading rs (rs == rd is undefined)
	movl RS, %eax
	movl %eax, btarget
	movl $LINK, RD
	movl $0, gpr
end
op BEQ primary 0x04 kind=br target=rel
	movl RS, %eax
	cmpl RT, %eax
	sete bflag
end
alt BEQ if rt=0
	cmpl $0, RS
	sete bflag
end
op BNE primary 0x05 kind=br target=rel
	movl RS, %eax
	cmpl RT, %eax
	setne bflag
end
alt BNE if rt=0
	cmpl $0, RS
	setne bflag
end
op BLEZ primary 0x06 kind=br target=rel
	cmpl $0, RS
	setle bflag
end
op BGTZ primary 0x07 kind=br target=rel
	cmpl $0, RS
	setg bflag
end
op BEQL primary 0x14 kind=brl target=rel
	movl RS, %eax
	cmpl RT, %eax
	sete bflag
end
op BNEL primary 0x15 kind=brl target=rel
	movl RS, %eax
	cmpl RT, %eax
	setne bflag
end
op BLEZL primary 0x16 kind=brl target=rel
	cmpl $0, RS
	setle bflag
end
op BGTZL primary 0x17 kind=brl target=rel
	cmpl $0, RS
	setg bflag
end
op BLTZ regimm 0x00 kind=br target=rel
	cmpl $0, RS
	setl bflag
end
op BGEZ regimm 0x01 kind=br target=rel
	cmpl $0, RS
	setge bflag
end
op BLTZL regimm 0x02 kind=brl target=rel
	cmpl $0, RS
	setl bflag
end
op BGEZL regimm 0x03 kind=brl target=rel
	cmpl $0, RS
	setge bflag
end
op BLTZAL regimm 0x10 kind=br target=rel
	cmpl $0, RS
	setl bflag
	movl $LINK, gpr+31*8
end
op BGEZAL regimm 0x11 kind=br target=rel
	cmpl $0, RS
	setge bflag
	movl $LINK, gpr+31*8
end
op BLTZALL regimm 0x12 kind=brl target=rel
	cmpl $0, RS
	setl bflag
	movl $LINK, gpr+31*8
end
op BGEZALL regimm 0x13 kind=brl target=rel
	cmpl $0, RS
	setge bflag
	movl $LINK, gpr+31*8
end

# ---------------------------------------------------------------- loads
# base = $sp: identity-mapped stack, one host load (byte/half via SIMMB/SIMMH)
op LB primary 0x20 dest=rt
	EA RS, vtlb_r
	jnz 1f
	xorl $3, %eax
	movsbl (%edx,%eax), %eax
	jmp 2f
1:	movl $EPC, %ecx
	call mem_r8
	movsbl %al, %eax
2:	movl %eax, RT
end
alt LB if rs=sp
	movsbl SIMMB(%esp), %eax
	movl %eax, RT
end
op LBU primary 0x24 dest=rt
	EA RS, vtlb_r
	jnz 1f
	xorl $3, %eax
	movzbl (%edx,%eax), %eax
	jmp 2f
1:	movl $EPC, %ecx
	call mem_r8
	movzbl %al, %eax
2:	movl %eax, RT
end
alt LBU if rs=sp
	movzbl SIMMB(%esp), %eax
	movl %eax, RT
end
op LH primary 0x21 dest=rt
	EA RS, vtlb_r
	jnz 1f
	xorl $2, %eax
	movswl (%edx,%eax), %eax
	jmp 2f
1:	movl $EPC, %ecx
	call mem_r16
	movswl %ax, %eax
2:	movl %eax, RT
end
alt LH if rs=sp
	movswl SIMMH(%esp), %eax
	movl %eax, RT
end
op LHU primary 0x25 dest=rt
	EA RS, vtlb_r
	jnz 1f
	xorl $2, %eax
	movzwl (%edx,%eax), %eax
	jmp 2f
1:	movl $EPC, %ecx
	call mem_r16
	movzwl %ax, %eax
2:	movl %eax, RT
end
alt LHU if rs=sp
	movzwl SIMMH(%esp), %eax
	movl %eax, RT
end
op LW primary 0x23 dest=rt
	EA RS, vtlb_r
	jnz 1f
	movl (%edx,%eax), %eax
	jmp 2f
1:	movl $EPC, %ecx
	call mem_r32
2:	movl %eax, RT
end
alt LW if rs=sp
	movl SIMM(%esp), %eax
	movl %eax, RT
end
op LWU primary 0x27 dest=rt
	EA RS, vtlb_r
	jnz 1f
	movl (%edx,%eax), %eax
	jmp 2f
1:	movl $EPC, %ecx
	call mem_r32
2:	xorl %edx, %edx
	W64 RT, RTH, RTT
end
op LD primary 0x37 dest=rt
	EA RS, vtlb_r
	jnz 1f
	movl 4(%edx,%eax), %ecx		# guest word at +4 is the low half
	movl (%edx,%eax), %edx
	movl %ecx, %eax
	jmp 2f
1:	movl $EPC, %ecx
	call mem_r64
2:	W64 RT, RTH, RTT
end
alt LD if rs=sp
	movl SIMM(%esp), %edx
	movl SIMM+4(%esp), %eax
	W64 RT, RTH, RTT
end
hop LL primary 0x30 op_ll
hop LLD primary 0x34 op_ll
hop LWL primary 0x22 op_lwl
hop LWR primary 0x26 op_lwr
hop LDL primary 0x1A op_ldl
hop LDR primary 0x1B op_ldr

# ---------------------------------------------------------------- stores
# The stack never holds code, so base = $sp stores skip write tracking.
op SB primary 0x28
	movl RT, %ecx
	EA RS, vtlb_w
	jnz 1f
	xorl $3, %eax
	movb %cl, (%edx,%eax)
	jmp 2f
1:	movl %ecx, %edx
	movl $EPC, %ecx
	call mem_w8
2:
end
alt SB if rs=sp
	movl RT, %eax
	movb %al, SIMMB(%esp)
end
op SH primary 0x29
	movl RT, %ecx
	EA RS, vtlb_w
	jnz 1f
	xorl $2, %eax
	movw %cx, (%edx,%eax)
	jmp 2f
1:	movl %ecx, %edx
	movl $EPC, %ecx
	call mem_w16
2:
end
alt SH if rs=sp
	movl RT, %eax
	movw %ax, SIMMH(%esp)
end
op SW primary 0x2B
	movl RT, %ecx
	EA RS, vtlb_w
	jnz 1f
	movl %ecx, (%edx,%eax)
	jmp 2f
1:	movl %ecx, %edx
	movl $EPC, %ecx
	call mem_w32
2:
end
alt SW if rs=sp
	movl RT, %eax
	movl %eax, SIMM(%esp)
end
hop SC primary 0x38 op_sc
hop SCD primary 0x3C op_sc
op SD primary 0x3F
	GETHI RT, RTH, RTT, %eax
	movl %eax, w64_hi
	EA RS, vtlb_w
	jnz 1f
	movl w64_hi, %ecx
	movl %ecx, (%edx,%eax)
	movl RT, %ecx
	movl %ecx, 4(%edx,%eax)
	jmp 2f
1:	movl RT, %edx
	movl $EPC, %ecx
	call mem_w64			# eax=addr edx=lo w64_hi=hi ecx=epc
2:
end
alt SD if rs=sp
	GETHI RT, RTH, RTT, %eax
	movl %eax, SIMM(%esp)
	movl RT, %eax
	movl %eax, SIMM+4(%esp)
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
# COP2 does not exist on the N64, but the VR4300 still decodes it (op_cop2):
# Coprocessor Unusable while Status.CU2 is clear, else a 64-bit latch.
hop COP2 primary 0x12 op_cop2
# Undefined COP0 functions do nothing on the VR4300 (n64-systemtest probes
# 0x20 with its exception vectors still empty, so no exception is raised).
op C0NOP00 cop0co 0x00
end
op C0NOP03 cop0co 0x03
end
op C0NOP04 cop0co 0x04
end
op C0NOP05 cop0co 0x05
end
op C0NOP07 cop0co 0x07
end
op C0NOP09 cop0co 0x09
end
op C0NOP0A cop0co 0x0A
end
op C0NOP0B cop0co 0x0B
end
op C0NOP0C cop0co 0x0C
end
op C0NOP0D cop0co 0x0D
end
op C0NOP0E cop0co 0x0E
end
op C0NOP0F cop0co 0x0F
end
op C0NOP10 cop0co 0x10
end
op C0NOP11 cop0co 0x11
end
op C0NOP12 cop0co 0x12
end
op C0NOP13 cop0co 0x13
end
op C0NOP14 cop0co 0x14
end
op C0NOP15 cop0co 0x15
end
op C0NOP16 cop0co 0x16
end
op C0NOP17 cop0co 0x17
end
op C0NOP19 cop0co 0x19
end
op C0NOP1A cop0co 0x1A
end
op C0NOP1B cop0co 0x1B
end
op C0NOP1C cop0co 0x1C
end
op C0NOP1D cop0co 0x1D
end
op C0NOP1E cop0co 0x1E
end
op C0NOP1F cop0co 0x1F
end
op C0NOP20 cop0co 0x20
end
op C0NOP21 cop0co 0x21
end
op C0NOP22 cop0co 0x22
end
op C0NOP23 cop0co 0x23
end
op C0NOP24 cop0co 0x24
end
op C0NOP25 cop0co 0x25
end
op C0NOP26 cop0co 0x26
end
op C0NOP27 cop0co 0x27
end
op C0NOP28 cop0co 0x28
end
op C0NOP29 cop0co 0x29
end
op C0NOP2A cop0co 0x2A
end
op C0NOP2B cop0co 0x2B
end
op C0NOP2C cop0co 0x2C
end
op C0NOP2D cop0co 0x2D
end
op C0NOP2E cop0co 0x2E
end
op C0NOP2F cop0co 0x2F
end
op C0NOP30 cop0co 0x30
end
op C0NOP31 cop0co 0x31
end
op C0NOP32 cop0co 0x32
end
op C0NOP33 cop0co 0x33
end
op C0NOP34 cop0co 0x34
end
op C0NOP35 cop0co 0x35
end
op C0NOP36 cop0co 0x36
end
op C0NOP37 cop0co 0x37
end
op C0NOP38 cop0co 0x38
end
op C0NOP39 cop0co 0x39
end
op C0NOP3A cop0co 0x3A
end
op C0NOP3B cop0co 0x3B
end
op C0NOP3C cop0co 0x3C
end
op C0NOP3D cop0co 0x3D
end
op C0NOP3E cop0co 0x3E
end
op C0NOP3F cop0co 0x3F
end


# ---------------------------------------------------------------- COP1 moves
op MFC1 cop1 0x00 dest=rt
	movl FS, %eax
	movl %eax, RT
end
op DMFC1 cop1 0x01 dest=rt
	movl FSD, %eax
	movl FSD+4, %edx
	W64 RT, RTH, RTT
end
hop CFC1 cop1 0x02 op_cfc1
op MTC1 cop1 0x04
	movl RT, %eax
	movl %eax, FS
end
op DMTC1 cop1 0x05
	GETHI RT, RTH, RTT, %edx
	movl RT, %eax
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
	EA RS, vtlb_r
	jnz 1f
	movl (%edx,%eax), %eax
	jmp 2f
1:	movl $EPC, %ecx
	call mem_r32
2:	movl %eax, FT
end
alt LWC1 if rs=sp
	movl SIMM(%esp), %eax
	movl %eax, FT
end
op LDC1 primary 0x35
	EA RS, vtlb_r
	jnz 1f
	movl 4(%edx,%eax), %ecx
	movl (%edx,%eax), %edx
	movl %ecx, %eax
	jmp 2f
1:	movl $EPC, %ecx
	call mem_r64
2:	movl %eax, FTD
	movl %edx, FTD+4
end
alt LDC1 if rs=sp
	movl SIMM+4(%esp), %eax
	movl %eax, FTD
	movl SIMM(%esp), %eax
	movl %eax, FTD+4
end
op SWC1 primary 0x39
	EA RS, vtlb_w
	jnz 1f
	movl FT, %ecx
	movl %ecx, (%edx,%eax)
	jmp 2f
1:	movl FT, %edx
	movl $EPC, %ecx
	call mem_w32
2:
end
alt SWC1 if rs=sp
	movl FT, %eax
	movl %eax, SIMM(%esp)
end
op SDC1 primary 0x3D
	EA RS, vtlb_w
	jnz 1f
	movl FTD+4, %ecx
	movl %ecx, (%edx,%eax)
	movl FTD, %ecx
	movl %ecx, 4(%edx,%eax)
	jmp 2f
1:	movl FTD+4, %ecx
	movl %ecx, w64_hi
	movl FTD, %edx
	movl $EPC, %ecx
	call mem_w64
2:
end
alt SDC1 if rs=sp
	movl FTD+4, %eax
	movl %eax, SIMM(%esp)
	movl FTD, %eax
	movl %eax, SIMM+4(%esp)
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
	D_ON
	fldl FSD
	faddl FTD
	fstpl FDD
	D_OFF
end
op SUB.D cop1D 0x01
	D_ON
	fldl FSD
	fsubl FTD
	fstpl FDD
	D_OFF
end
op MUL.D cop1D 0x02
	D_ON
	fldl FSD
	fmull FTD
	fstpl FDD
	D_OFF
end
op DIV.D cop1D 0x03
	D_ON
	fldl FSD
	fdivl FTD
	fstpl FDD
	D_OFF
end
op SQRT.D cop1D 0x04
	D_ON
	fldl FSD
	fsqrt
	fstpl FDD
	D_OFF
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

# compares: fucomp + fnstsw/sahf set ZF/PF/CF like ucomiss (PF =
# unordered; P5 has no fucomip)
%for C in 0 1 2 3 4 5 6 7 8 9 10 11 12 13 14 15
op C.$C.S cop1S 0x30+$C
	flds FT
	flds FS
	fucomp %st(1)
	fnstsw %ax
	sahf
	fstp %st(0)
	FCOND $C
end
op C.$C.D cop1D 0x30+$C
	fldl FTD
	fldl FSD
	fucomp %st(1)
	fnstsw %ax
	sahf
	fstp %st(0)
	FCOND $C
end
%end

# ---------------------------------------------------------------- reserved
hop RESERVED primary -1 op_reserved kind=jx

