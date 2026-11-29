# optn64 LLE core: the SP (RSP registers, DMA, run control).
#
# Registers (0x04040000): MEM_ADDR, DRAM_ADDR, RD_LEN, WR_LEN, STATUS,
# DMA_FULL, DMA_BUSY, SEMAPHORE; PC at 0x04080000.  The RSP reads the same
# registers as its COP0 0..7.
#
# DMA (n64-systemtest tests/sp_memory, measured): both addresses are 8-byte
# aligned; a row is (len | 7) + 1 bytes; count + 1 rows, the RDRAM address
# skipping `skip` bytes after each; the SP address wraps within its 4 KiB
# bank (DMEM or IMEM, never crossing).  Afterwards both address registers
# point past the transfer and the length registers read back count 0,
# length 0xFF8 (skip kept).
#
# STATUS writes are clear/set bit pairs; a pair with both bits does
# nothing.  Clearing HALT starts the RSP (rsp.s), which then runs in
# step with the CPU at 62.5 MHz against 93.75 MHz.

	.include "defs.inc"
	.include "lle.inc"

	.set MI_SP, 0x01

	.set ST_HALT,	0x0001
	.set ST_BROKE,	0x0002
	.set ST_SSTEP,	0x0020
	.set ST_INTBRK,	0x0040

	.bss
	.balign 4
	.globl sp_regs, sp_pc, sp_npc, rsp_run
sp_regs:	.space 8*4		# MEM DRAM RDLEN WRLEN STATUS FULL BUSY SEMA
sp_pc:		.space 4		# next RSP instruction (IMEM offset)
sp_npc:		.space 4		# the one after it
rsp_run:	.space 4		# the RSP is running
	.text

	.globl sp_init
sp_init:
	movl $ST_HALT, sp_regs+4*4
	movl $0, sp_pc
	movl $4, sp_npc
	movl $0, rsp_run
	ret

# sp_reg_r(eax = register 0..7) -> eax ; sp_reg_w(eax = register, edx = value)
	.globl sp_reg_r, sp_reg_w
sp_reg_r:
	cmpl $7, %eax
	je 1f
	cmpl $5, %eax			# DMA_FULL / DMA_BUSY (DMA is immediate)
	je 2f
	cmpl $6, %eax
	je 2f
	movl sp_regs(,%eax,4), %eax
	ret
1:	movl sp_regs+7*4, %eax		# SEMAPHORE: read returns it and sets it
	movl $1, sp_regs+7*4
	ret
2:	xorl %eax, %eax
	ret

sp_reg_w:
	cmpl $0, %eax
	je 1f
	cmpl $1, %eax
	je 2f
	cmpl $2, %eax
	je sp_dma_read
	cmpl $3, %eax
	je sp_dma_write
	cmpl $4, %eax
	je sp_status_w
	cmpl $7, %eax
	je 3f
	ret
# The address registers are double-buffered: writes go to a pending copy;
# reads show the current transfer's addresses until a length write starts
# a DMA from the pending ones (krom RSPTest DMAAlignment-SP: "if only
# RDRAM/SPMEM is written to, the values aren't visible when read"; a
# second length write repeats the transfer from the same addresses)
1:	andl $0x1FF8, %edx		# MEM_ADDR: bank + 8-aligned offset
	movl %edx, sp_pmem
	ret
2:	andl $0x00FFFFF8, %edx		# DRAM_ADDR: 24 bits, 8-aligned
	movl %edx, sp_pdram
	ret
3:	movl $0, sp_regs+7*4		# SEMAPHORE: any write releases
	ret

# CPU-side access at physical 0x04040000..0x040FFFFF
	.bss
	.globl sp_pmem, sp_pdram
sp_pmem:	.space 4
sp_pdram:	.space 4
	.text
	.globl sp_io_r, sp_io_w
sp_io_r:
	movl %eax, %edx
	andl $0x000FFFFF, %edx
	cmpl $0x80000, %edx
	je 1f
	cmpl $0x40000, %edx
	jb 9f
	cmpl $0x40020, %edx
	jae 9f
	andl $0x1C, %eax
	shrl $2, %eax
	jmp sp_reg_r
1:	movl sp_pc, %eax
	ret
9:	xorl %eax, %eax
	ret
sp_io_w:
	movl %eax, %ecx
	andl $0x000FFFFF, %ecx
	cmpl $0x80000, %ecx
	je 1f
	cmpl $0x40000, %ecx
	jb 9f
	cmpl $0x40020, %ecx
	jae 9f
	andl $0x1C, %eax
	shrl $2, %eax
	jmp sp_reg_w
1:	andl $0xFFC, %edx		# PC
	movl %edx, sp_pc
	addl $4, %edx
	andl $0xFFC, %edx
	movl %edx, sp_npc
	jmp rsp_pc_written
9:	ret

# ------------------------------------------------------------------ DMA

	.bss
dm_len:		.space 4
dm_rows:	.space 4
dm_skip:	.space 4
	.text

# dma_params(edx = length register) -> dm_len/rows/skip; esi = bank,
# edi = SP offset, ebp = RDRAM address
dma_params:
	movl sp_pmem, %eax		# the transfer starts from the pending
	movl %eax, sp_regs		# addresses
	movl sp_pdram, %eax
	movl %eax, sp_regs+4
	movl %edx, %eax
	andl $0xFFF, %eax
	orl $7, %eax
	incl %eax
	movl %eax, dm_len
	movl %edx, %eax
	shrl $12, %eax
	andl $0xFF, %eax
	incl %eax
	movl %eax, dm_rows
	movl %edx, %eax
	shrl $20, %eax
	andl $0xFF8, %eax
	movl %eax, dm_skip
	movl sp_regs, %esi
	movl %esi, %edi
	andl $0x1000, %esi
	andl $0x0FF8, %edi
	movl sp_regs+4, %ebp
	ret

# dma_done(edx = length register written) -- registers after the transfer
dma_done:
	orl %edi, %esi
	movl %esi, sp_regs
	andl $0x00FFFFF8, %ebp
	movl %ebp, sp_regs+4
	andl $0xFFF00000, %edx		# count 0, length 0xFF8, skip kept
	orl $0xFF8, %edx
	movl %edx, sp_regs+2*4
	movl %edx, sp_regs+3*4
	ret

# sp_dma_read(edx = RD_LEN): RDRAM -> DMEM/IMEM
sp_dma_read:
	pushl %ebx
	pushl %esi
	pushl %edi
	pushl %ebp
	pushl %edx
	call dma_params
1:	movl dm_len, %ecx
2:	movl %ebp, %eax
	andl $0x00FFFFFC, %eax
	call rd32
	leal (%esi,%edi), %edx
	movl %eax, spmem(%edx)
	addl $4, %edi
	andl $0xFFF, %edi
	addl $4, %ebp
	subl $4, %ecx
	jnz 2b
	decl dm_rows			# skip between rows, not after the
	jz 4f				# last (krom DMAAlignment-SP)
	addl dm_skip, %ebp
	jmp 1b
4:
	popl %edx
	call dma_done
	popl %ebp
	popl %edi
	popl %esi
	popl %ebx
	ret

# sp_dma_write(edx = WR_LEN): DMEM/IMEM -> RDRAM
sp_dma_write:
	pushl %ebx
	pushl %esi
	pushl %edi
	pushl %ebp
	pushl %edx
	call dma_params
1:	movl dm_len, %ecx
2:	leal (%esi,%edi), %edx
	movl spmem(%edx), %edx
	movl %ebp, %eax
	andl $0x00FFFFFC, %eax
	cmpl $RDRAM_SIZE, %eax
	jae 3f
	movl %edx, rdram(%eax)
3:	addl $4, %edi
	andl $0xFFF, %edi
	addl $4, %ebp
	subl $4, %ecx
	jnz 2b
	decl dm_rows			# skip between rows, not after the
	jz 4f				# last (krom DMAAlignment-SP)
	addl dm_skip, %ebp
	jmp 1b
4:
	popl %edx
	call dma_done
	popl %ebp
	popl %edi
	popl %esi
	popl %ebx
	ret

# ------------------------------------------------------------------ STATUS

# sp_status_w(edx = value): clear/set pairs; both bits set: no change
#   0/1 halt, 2 clear broke, 3/4 interrupt, 5/6 sstep, 7/8 intbreak,
#   9/10 .. 23/24 signals 0..7
	.globl sp_status_w
sp_status_w:
	pushl %ebx
	movl sp_regs+4*4, %ebx
	movl %edx, %eax			# halt
	andl $3, %eax
	cmpl $1, %eax
	jne 1f
	andl $~ST_HALT, %ebx
1:	cmpl $2, %eax
	jne 2f
	orl $ST_HALT, %ebx
2:	testl $4, %edx			# clear broke
	jz 3f
	andl $~ST_BROKE, %ebx
3:	movl %edx, %eax			# interrupt (MI)
	shrl $3, %eax
	andl $3, %eax
	cmpl $1, %eax
	jne 4f
	pushl %edx
	movl $MI_SP, %eax
	call mi_clear
	popl %edx
	jmp 5f
4:	cmpl $2, %eax
	jne 5f
	pushl %edx
	movl $MI_SP, %eax
	call mi_raise
	popl %edx
5:	movl %edx, %eax			# sstep
	shrl $5, %eax
	andl $3, %eax
	cmpl $1, %eax
	jne 6f
	andl $~ST_SSTEP, %ebx
6:	cmpl $2, %eax
	jne 7f
	orl $ST_SSTEP, %ebx
7:	movl %edx, %eax			# intbreak
	shrl $7, %eax
	andl $3, %eax
	cmpl $1, %eax
	jne 8f
	andl $~ST_INTBRK, %ebx
8:	cmpl $2, %eax
	jne 9f
	orl $ST_INTBRK, %ebx
9:	movl $0, %ecx			# signals 0..7
10:	movl %edx, %eax
	pushl %ecx
	leal 9(%ecx,%ecx), %ecx
	shrl %cl, %eax
	popl %ecx
	andl $3, %eax
	cmpl $1, %eax
	jne 11f
	leal 7(%ecx), %eax
	btrl %eax, %ebx
	jmp 12f
11:	cmpl $2, %eax
	jne 12f
	leal 7(%ecx), %eax
	btsl %eax, %ebx
12:	incl %ecx
	cmpl $8, %ecx
	jb 10b
	movl %ebx, sp_regs+4*4
	popl %ebx
	jmp rsp_update_run

# rsp_update_run -- the RSP runs while HALT is clear
	.globl rsp_update_run
rsp_update_run:
	testl $ST_HALT, sp_regs+4*4
	jnz 1f
	cmpl $0, rsp_run
	jne 2f
	movl $1, rsp_run
	jmp rsp_started
1:	movl $0, rsp_run
2:	ret

# sp_done -- (scheduler slot EV_SP: unused by the LLE SP)
	.globl sp_done
sp_done:
	ret

# rsp_break -- BREAK: halt and broke; interrupt if INTBREAK
	.globl rsp_break
rsp_break:
	orl $ST_HALT | ST_BROKE, sp_regs+4*4
	movl $0, rsp_run
	testl $ST_INTBRK, sp_regs+4*4
	jz 1f
	movl $MI_SP, %eax
	jmp mi_raise
1:	ret
