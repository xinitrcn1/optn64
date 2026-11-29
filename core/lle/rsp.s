# optn64 LLE core: the RSP scalar unit (an interpreter running the game's
# own microcode).
#
# MIPS R4000-style 32-bit integer core without exceptions: no overflow
# traps, unknown encodings do nothing; 12-bit PC within IMEM with branch
# delay slots; loads/stores address DMEM bytewise with 4 KiB wrap-around
# (unaligned accesses allowed); COP0 registers 0..7 are the SP registers,
# 8..15 the DP registers; BREAK halts (sp.s).  COP2 and LWC2/SWC2 are the
# vector unit (vu.s).  It runs in step with the CPU: two RSP cycles for
# every three CPU cycles (62.5 / 93.75 MHz), one instruction per cycle.
# (RSP behaviour: n64brew.dev "Reality Signal Processor"; n64-systemtest
# tests/rsp.)

	.include "defs.inc"
	.include "lle.inc"

	.set ST_SSTEP, 0x0020

	.bss
	.balign 16
	.globl rsp_gpr, rsp_cur
rsp_gpr:	.space 32*4
rsp_cur:	.space 4		# executing instruction's IMEM offset
rsp_acc:	.space 4		# RSP cycles owed (x3)
rsp_last:	.space 4		# CPU cycle count at the last catch-up
	.text

	.macro RS r
	movl %ebx, \r
	shrl $21, \r
	andl $31, \r
	.endm
	.macro RT r
	movl %ebx, \r
	shrl $16, \r
	andl $31, \r
	.endm
	.macro RD r
	movl %ebx, \r
	shrl $11, \r
	andl $31, \r
	.endm

# rsp_catch_up -- called from the CPU loop while the RSP runs: execute the
# RSP cycles that correspond to the CPU cycles since the last call
	.globl rsp_catch_up, rsp_pc_written, rsp_started
rsp_catch_up:
	pushl %ebx
	movl cyc_lo, %eax
	movl %eax, %edx
	subl rsp_last, %eax
	movl %edx, rsp_last
	addl %eax, %eax			# 2 RSP cycles per 3 CPU cycles
	addl %eax, rsp_acc
1:	cmpl $3, rsp_acc
	jb 9f
	subl $3, rsp_acc
	movl rsp_acc, %eax		# the RCP cycle this step runs at (for
	xorl %edx, %edx			# DPC_CLOCK): now, less the steps still
	movl $3, %ecx			# owed in this batch
	divl %ecx
	movl %eax, rsp_owed
	movl $1, in_rsp
	call rsp_step
	movl $0, in_rsp
	cmpl $0, rsp_run
	jne 1b
	movl $0, rsp_acc
9:	popl %ebx
	ret
	.bss
	.globl in_rsp, rsp_owed
in_rsp:		.space 4
rsp_owed:	.space 4
	.text
rsp_started:				# (sp.s: HALT was cleared)
	movl cyc_lo, %eax
	movl %eax, rsp_last
	movl $0, rsp_acc
	ret
rsp_pc_written:
	ret

# rsp_step -- one instruction
	.globl rsp_step
rsp_step:
	movl sp_pc, %eax
	movl %eax, rsp_cur
	movl spmem+0x1000(%eax), %ebx	# IMEM, word-native
	movl sp_npc, %edx
	movl %edx, sp_pc
	addl $4, %edx
	andl $0xFFC, %edx
	movl %edx, sp_npc
	movl %ebx, %eax
	shrl $26, %eax
	call *r_primary(,%eax,4)
	movl $0, rsp_gpr
	testl $ST_SSTEP, sp_regs+4*4	# single step: halt after each one
	jz 1f
	orl $1, sp_regs+4*4
	movl $0, rsp_run
1:	ret

	.section .rodata
	.balign 4
r_primary:
	.long r_special, r_regimm, r_j, r_jal, r_beq, r_bne, r_blez, r_bgtz
	.long r_addi, r_addi, r_slti, r_sltiu, r_andi, r_ori, r_xori, r_lui
	.long r_cop0, r_nop, rsp_cop2, r_nop, r_nop, r_nop, r_nop, r_nop
	.long r_nop, r_nop, r_nop, r_nop, r_nop, r_nop, r_nop, r_nop
	.long r_lb, r_lh, r_nop, r_lw, r_lbu, r_lhu, r_nop, r_lw
	.long r_sb, r_sh, r_nop, r_sw, r_nop, r_nop, r_nop, r_nop
	.long r_nop, r_nop, rsp_lwc2, r_nop, r_nop, r_nop, r_nop, r_nop
	.long r_nop, r_nop, rsp_swc2, r_nop, r_nop, r_nop, r_nop, r_nop
r_spec:
	.long r_sll, r_nop, r_srl, r_sra, r_sllv, r_nop, r_srlv, r_srav
	.long r_jr, r_jalr, r_nop, r_nop, r_nop, r_break, r_nop, r_nop
	.rept 16
	.long r_nop
	.endr
	.long r_add, r_add, r_sub, r_sub, r_and, r_or, r_xor, r_nor
	.long r_nop, r_nop, r_slt, r_sltu, r_nop, r_nop, r_nop, r_nop
	.rept 16
	.long r_nop
	.endr
	.text

r_nop:	ret

r_special:
	movl %ebx, %eax
	andl $63, %eax
	jmp *r_spec(,%eax,4)

	.macro SETRD
	RD %ecx
	movl %eax, rsp_gpr(,%ecx,4)
	ret
	.endm
	.macro SETRT
	RT %ecx
	movl %eax, rsp_gpr(,%ecx,4)
	ret
	.endm
	.macro GETRS dst
	RS \dst
	movl rsp_gpr(,\dst,4), \dst
	.endm
	.macro GETRT dst
	RT \dst
	movl rsp_gpr(,\dst,4), \dst
	.endm

r_sll:	GETRT %eax
	movl %ebx, %ecx
	shrl $6, %ecx
	shll %cl, %eax
	SETRD
r_srl:	GETRT %eax
	movl %ebx, %ecx
	shrl $6, %ecx
	shrl %cl, %eax
	SETRD
r_sra:	GETRT %eax
	movl %ebx, %ecx
	shrl $6, %ecx
	sarl %cl, %eax
	SETRD
r_sllv:	GETRS %ecx			# (rs read first: rd may be rs)
	GETRT %eax
	shll %cl, %eax
	SETRD
r_srlv:	GETRS %ecx
	GETRT %eax
	shrl %cl, %eax
	SETRD
r_srav:	GETRS %ecx
	GETRT %eax
	sarl %cl, %eax
	SETRD
r_add:	GETRS %eax
	GETRT %edx
	addl %edx, %eax
	SETRD
r_sub:	GETRS %eax
	GETRT %edx
	subl %edx, %eax
	SETRD
r_and:	GETRS %eax
	GETRT %edx
	andl %edx, %eax
	SETRD
r_or:	GETRS %eax
	GETRT %edx
	orl %edx, %eax
	SETRD
r_xor:	GETRS %eax
	GETRT %edx
	xorl %edx, %eax
	SETRD
r_nor:	GETRS %eax
	GETRT %edx
	orl %edx, %eax
	notl %eax
	SETRD
r_slt:	GETRS %eax
	GETRT %edx
	cmpl %edx, %eax
	setl %al
	movzbl %al, %eax
	SETRD
r_sltu:	GETRS %eax
	GETRT %edx
	cmpl %edx, %eax
	setb %al
	movzbl %al, %eax
	SETRD

r_break:
	jmp rsp_break

# ---- jumps and branches (targets wrap within IMEM)
	.macro LINK reg
	movl rsp_cur, %eax
	addl $8, %eax
	andl $0xFFC, %eax
	movl %eax, rsp_gpr+\reg*4
	.endm
r_goto:					# sp_npc = eax
	andl $0xFFC, %eax
	movl %eax, sp_npc
	ret
r_btarget:				# taken branch: cur + 4 + (imm << 2)
	movswl %bx, %eax
	shll $2, %eax
	addl rsp_cur, %eax
	addl $4, %eax
	jmp r_goto
r_j:	movl %ebx, %eax
	shll $2, %eax
	jmp r_goto
r_jal:	LINK 31
	jmp r_j
r_jr:	GETRS %eax
	jmp r_goto
r_jalr:	GETRS %edx			# target before the link (rd may be rs)
	pushl %edx
	movl rsp_cur, %eax
	addl $8, %eax
	andl $0xFFC, %eax
	RD %ecx
	movl %eax, rsp_gpr(,%ecx,4)
	popl %eax
	jmp r_goto
r_beq:	GETRS %eax
	GETRT %edx
	cmpl %edx, %eax
	je r_btarget
	ret
r_bne:	GETRS %eax
	GETRT %edx
	cmpl %edx, %eax
	jne r_btarget
	ret
r_blez:	GETRS %eax
	testl %eax, %eax
	jle r_btarget
	ret
r_bgtz:	GETRS %eax
	testl %eax, %eax
	jg r_btarget
	ret
r_regimm:
	GETRS %eax			# rs before a link (rs may be r31)
	RT %ecx
	testl $0x10, %ecx		# BLTZAL / BGEZAL: link always
	jz 1f
	pushl %eax
	LINK 31
	popl %eax
1:	andl $0x0F, %ecx
	cmpl $0, %ecx
	je 2f
	cmpl $1, %ecx
	je 3f
	ret
2:	testl %eax, %eax
	js r_btarget
	ret
3:	testl %eax, %eax
	jns r_btarget
	ret

# ---- immediates
r_addi:	GETRS %eax
	movswl %bx, %edx
	addl %edx, %eax
	SETRT
r_slti:	GETRS %eax
	movswl %bx, %edx
	cmpl %edx, %eax
	setl %al
	movzbl %al, %eax
	SETRT
r_sltiu:
	GETRS %eax
	movswl %bx, %edx
	cmpl %edx, %eax
	setb %al
	movzbl %al, %eax
	SETRT
r_andi:	GETRS %eax
	movzwl %bx, %edx
	andl %edx, %eax
	SETRT
r_ori:	GETRS %eax
	movzwl %bx, %edx
	orl %edx, %eax
	SETRT
r_xori:	GETRS %eax
	movzwl %bx, %edx
	xorl %edx, %eax
	SETRT
r_lui:	movl %ebx, %eax
	shll $16, %eax
	SETRT

# ---- DMEM access (big-endian bytes, 4 KiB wrap)
	.globl dmem_r8, dmem_w8
dmem_r8:				# eax = address -> eax = byte
	andl $0xFFF, %eax
	xorl $3, %eax
	movzbl spmem(%eax), %eax
	ret
dmem_w8:				# eax = address, dl = byte
	andl $0xFFF, %eax
	xorl $3, %eax
	movb %dl, spmem(%eax)
	ret
r_ea:	GETRS %eax
	movswl %bx, %edx
	addl %edx, %eax
	ret
# load n bytes big-endian from eax -> eax
ldn:	pushl %esi
	pushl %edi
	movl %eax, %esi
	movl %ecx, %edi
	xorl %edx, %edx
1:	movl %esi, %eax
	pushl %edx
	call dmem_r8
	popl %edx
	shll $8, %edx
	orl %eax, %edx
	incl %esi
	decl %edi
	jnz 1b
	movl %edx, %eax
	popl %edi
	popl %esi
	ret
# store the low ecx bytes of edx big-endian at eax
stn:	pushl %esi
	pushl %edi
	pushl %ebx
	movl %eax, %esi
	movl %ecx, %edi
	movl %edx, %ebx
	leal -1(%ecx), %ecx		# start with the most significant byte
	shll $3, %ecx
1:	movl %ebx, %edx
	shrl %cl, %edx
	movl %esi, %eax
	pushl %ecx
	call dmem_w8
	popl %ecx
	incl %esi
	subl $8, %ecx
	decl %edi
	jnz 1b
	popl %ebx
	popl %edi
	popl %esi
	ret
r_lb:	call r_ea
	call dmem_r8
	movsbl %al, %eax
	SETRT
r_lbu:	call r_ea
	call dmem_r8
	SETRT
r_lh:	call r_ea
	movl $2, %ecx
	call ldn
	movswl %ax, %eax
	SETRT
r_lhu:	call r_ea
	movl $2, %ecx
	call ldn
	movzwl %ax, %eax
	SETRT
r_lw:	call r_ea
	movl $4, %ecx
	call ldn
	SETRT
r_sb:	call r_ea
	GETRT %edx
	jmp dmem_w8
r_sh:	call r_ea
	GETRT %edx
	movl $2, %ecx
	jmp stn
r_sw:	call r_ea
	GETRT %edx
	movl $4, %ecx
	jmp stn

# ---- COP0: SP registers 0..7, DP registers 8..15
r_cop0:	RS %eax
	cmpl $0, %eax
	je 1f
	cmpl $4, %eax
	je 2f
	ret
1:	RD %eax				# MFC0
	andl $15, %eax
	cmpl $8, %eax
	jae 3f
	call sp_reg_r
	SETRT
3:	subl $8, %eax
	call dp_reg_r
	SETRT
2:	GETRT %edx			# MTC0
	RD %eax
	andl $15, %eax
	cmpl $8, %eax
	jae 4f
	jmp sp_reg_w
4:	subl $8, %eax
	jmp dp_reg_w
