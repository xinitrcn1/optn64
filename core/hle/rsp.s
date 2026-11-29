# optn64 HLE core: RSP tasks are recognised from the OSTask in DMEM and run
# natively (gfx.s, audio.s, jpeg.s); the SP reports them done SP_TASK_CYC
# later.

	.include "defs.inc"

	.set MI_SP, 0x01
	.set MI_DP, 0x20
	.set EV_SP, 3
	.set SP_TASK_CYC,	10000		# RSP task latency seen by the game (ticks)

	.text

# rsp_start -- the SP was started: run the OSTask in DMEM at 0xFC0 with HLE
	.globl rsp_start
rsp_start:
	movl spmem+0xFC0, %eax		# type
	cmpl $1, %eax
	je 1f
	cmpl $2, %eax
	je 2f
	cmpl $4, %eax
	jne 4f
	call jpeg_task
	jmp 3f
4:	DMSG "sp: task type "
	DHEX %eax
	DNL
	jmp 3f
1:	.ifdef DEBUG
	incl st_gfx
	.endif
	TSCP_BEGIN
	call gfx_task
	TSCP_END tscp_gfx
	jmp 3f
2:	.ifdef DEBUG
	incl st_aud
	.endif
	TSCP_BEGIN
	call audio_task
	TSCP_END tscp_aud
3:	movl $EV_SP, %eax
	movl $SP_TASK_CYC, %edx
	jmp ev_schedule

# sp_done -- event: the HLE'd task finishes
	.globl sp_done
sp_done:
	orl $0x203, sp_regs+4*4		# halt | broke | signal 2 (task done)
	testl $0x40, sp_regs+4*4
	jz 1f
	movl $MI_SP, %eax
	call mi_raise
1:	cmpl $1, spmem+0xFC0
	jne 2f
	movl $MI_DP, %eax		# graphics: RDP finished (full sync)
	call mi_raise
2:	ret

