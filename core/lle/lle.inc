# optn64 LLE core: definitions shared by the VR4300 interpreter files.

	.set RDRAM_SIZE,	0x00800000

	# COP0 registers
	.set C0_INDEX, 0
	.set C0_RANDOM, 1
	.set C0_ENTRYLO0, 2
	.set C0_ENTRYLO1, 3
	.set C0_CONTEXT, 4
	.set C0_PAGEMASK, 5
	.set C0_WIRED, 6
	.set C0_BADVADDR, 8
	.set C0_COUNT, 9
	.set C0_ENTRYHI, 10
	.set C0_COMPARE, 11
	.set C0_STATUS, 12
	.set C0_CAUSE, 13
	.set C0_EPC, 14
	.set C0_PRID, 15
	.set C0_CONFIG, 16
	.set C0_LLADDR, 17
	.set C0_WATCHLO, 18
	.set C0_WATCHHI, 19
	.set C0_XCONTEXT, 20
	.set C0_PARITY, 26
	.set C0_CACHEERR, 27
	.set C0_TAGLO, 28
	.set C0_TAGHI, 29
	.set C0_ERROREPC, 30

	# Status bits
	.set ST_IE,	0x00000001
	.set ST_EXL,	0x00000002
	.set ST_ERL,	0x00000004
	.set ST_KSU,	0x00000018
	.set ST_UX,	0x00000020
	.set ST_SX,	0x00000040
	.set ST_KX,	0x00000080
	.set ST_BEV,	0x00400000
	.set ST_FR,	0x04000000
	.set ST_CU0,	0x10000000
	.set ST_CU1,	0x20000000
	.set ST_CU2,	0x40000000
	.set ST_CU3,	0x80000000

	.set CAUSE_BD,	0x80000000
	.set CAUSE_IP7,	0x00008000

	# exception codes
	.set EXC_INT,	0
	.set EXC_MOD,	1
	.set EXC_TLBL,	2
	.set EXC_TLBS,	3
	.set EXC_ADEL,	4
	.set EXC_ADES,	5
	.set EXC_SYS,	8
	.set EXC_BP,	9
	.set EXC_RI,	10
	.set EXC_CPU,	11
	.set EXC_OV,	12
	.set EXC_TR,	13
	.set EXC_FPE,	15
	.set EXC_WATCH,	23

	# events (same numbering as the common RCP code)
	.set EV_VI, 0
	.set EV_TIMER, 1
	.set EV_AI, 2
	.set EV_SP, 3
	.set EV_PI, 4
	.set EV_N, 5

	# access kinds for xlat
	.set ACC_LOAD,	0
	.set ACC_STORE,	1
	.set ACC_FETCH,	2

# instruction fields of %ebx (the current instruction) into a register
	.macro F_RS r
	movl %ebx, \r
	shrl $21, \r
	andl $31, \r
	.endm
	.macro F_RT r
	movl %ebx, \r
	shrl $16, \r
	andl $31, \r
	.endm
	.macro F_RD r
	movl %ebx, \r
	shrl $11, \r
	andl $31, \r
	.endm
	.macro F_SA r
	movl %ebx, \r
	shrl $6, \r
	andl $31, \r
	.endm
	.macro F_IMM r			# sign-extended imm16
	movswl %bx, \r
	.endm
	.macro F_UIMM r			# zero-extended imm16
	movzwl %bx, \r
	.endm

# GPR n (register holding n): low and high words
	.macro GLO n
	gpr(,\n,8)
	.endm

# store edx:eax to GPR r (r0 is cleared after every instruction)
	.macro SETG r
	movl %eax, gpr(,\r,8)
	movl %edx, gpr+4(,\r,8)
	.endm
# store sign-extended eax to GPR r
	.macro SETG32 r
	cltd
	movl %eax, gpr(,\r,8)
	movl %edx, gpr+4(,\r,8)
	.endm
