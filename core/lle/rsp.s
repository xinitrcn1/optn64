# optn64 LLE core: the RSP runs the game's own microcode.
#
# Not implemented yet: a started task is reported done at once without
# running, so games boot but draw and play nothing.

	.include "defs.inc"

	.set MI_SP, 0x01
	.set MI_DP, 0x20
	.set EV_SP, 3
	.set SP_TASK_CYC,	10000		# RSP task latency seen by the game (ticks)

	.text

	.globl rsp_start
rsp_start:
	cmpl $0, rsp_warned
	jne 1f
	movl $1, rsp_warned
	DMSG "rsp: LLE interpreter not implemented yet; tasks are skipped\n"
1:	movl $EV_SP, %eax
	movl $SP_TASK_CYC, %edx
	jmp ev_schedule

# sp_done -- event: the task finishes
	.globl sp_done
sp_done:
	orl $0x203, sp_regs+4*4		# halt | broke | signal 2 (task done)
	testl $0x40, sp_regs+4*4
	jz 1f
	movl $MI_SP, %eax
	call mi_raise
1:	ret

	.bss
rsp_warned:	.space 4
