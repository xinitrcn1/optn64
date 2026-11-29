# optn64 core: placeholders for subsystems of later milestones
# (docs/roadmap.md).  Each is replaced by its own file when it lands.

	.include "defs.inc"

	.text
	.globl gfx_task, rdp_run_dp, audio_task, audio_out
	.globl flash_r32, flash_w32, flash_dma_read, flash_dma_write

gfx_task:			# M5: F3DEX2 HLE + rasterizer
rdp_run_dp:			# M5: RDP commands sent through DPC_START/END
audio_task:			# M8: audio microcode HLE
audio_out:			# M8: AI buffer -> shim
flash_w32:			# M9: FlashRAM saves
flash_dma_write:
	ret

flash_r32:
	xorl %eax, %eax
	ret

flash_dma_read:			# esi=offset edi=dram ebx=len: erased flash reads 0xFF
	pushl %edi
	pushl %ebx
1:	testl %ebx, %ebx
	jz 2f
	movl %edi, %eax
	xorl $3, %eax
	andl $0x7FFFFF, %eax
	movb $0xFF, rdram(%eax)
	incl %edi
	decl %ebx
	jmp 1b
2:	popl %ebx
	popl %edi
	ret
