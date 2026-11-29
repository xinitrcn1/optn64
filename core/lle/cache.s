# optn64 LLE core: VR4300 primary caches.
#
# I-cache 16 KiB, 32-byte lines; D-cache 8 KiB, 16-byte lines, write-back
# with write allocation; both direct-mapped, indexed by virtual address and
# tagged with the physical page (VR4300 User's Manual, ch. 11).  Lines hold
# real data, so a cached read after an uncached write sees stale contents
# until the line is invalidated, as on hardware.  TagLo: PTagLo (paddr
# 31:12) in bits 27:8, PState in 7:6 (D valid = 3, I valid = 2), as
# n64-systemtest tests/cop0 expects.
#
# Miss and uncached costs are charged in cycles (first approximations to be
# tuned against timing tests).

	.include "defs.inc"
	.include "lle.inc"

	.set IC_LINES, 512
	.set DC_LINES, 512
	.set IC_MISS, 48		# cycles: I-cache line fill
	.set DC_MISS, 40		# D-cache line fill
	.set DC_WB, 40			# dirty line write-back
	.set UC_WORD, 32		# uncached word access

	.bss
	.balign 16
# line: tag (paddr >> 12), flags (bit0 valid, bit1 dirty), pad, data
ic_tag:		.space IC_LINES*4
ic_flags:	.space IC_LINES*4
ic_data:	.space IC_LINES*32	# words in guest order, native endianness
dc_tag:		.space DC_LINES*4
dc_flags:	.space DC_LINES*4
dc_data:	.space DC_LINES*16
	.globl ic_missed, ic_flags
ic_missed:	.space 4		# set by an I-cache miss
	.text

	.macro CHARGE n
	addl $\n, cyc_lo
	adcl $0, cyc_hi
	.endm

# ------------------------------------------------------------------ I-cache

# ic_fetch(eax = vaddr, edx = paddr) -> eax = instruction word
	.globl ic_fetch
ic_fetch:
	pushl %esi
	movl %eax, %esi
	shrl $5, %esi
	andl $IC_LINES-1, %esi		# line index
	movl %edx, %ecx
	shrl $12, %ecx
	testl $1, ic_flags(,%esi,4)
	jz 1f
	cmpl %ecx, ic_tag(,%esi,4)
	je 2f
1:	movl $1, ic_missed		# miss: fill the line
	pushl %eax
	pushl %edx
	movl %esi, %eax
	call ic_fill
	popl %edx
	popl %eax
2:	shrl $2, %eax			# word within the line
	andl $7, %eax
	shll $5, %esi
	movl ic_data(%esi,%eax,4), %eax
	popl %esi
	ret

# ic_fill(eax = line, edx = paddr in the line): read 8 words from memory
ic_fill:
	pushl %ebx
	pushl %edi
	movl %eax, %ebx
	movl %edx, %eax
	shrl $12, %eax
	movl %eax, ic_tag(,%ebx,4)
	movl $1, ic_flags(,%ebx,4)
	andl $~31, %edx
	movl %ebx, %edi
	shll $5, %edi
	addl $ic_data, %edi
	movl $8, %ebx
3:	pushl %edx
	movl %edx, %eax
	call rd32
	movl %eax, (%edi)
	popl %edx
	addl $4, %edx
	addl $4, %edi
	decl %ebx
	jnz 3b
	CHARGE IC_MISS
	popl %edi
	popl %ebx
	ret

# ------------------------------------------------------------------ D-cache

# dc_line(eax = vaddr, edx = paddr) -> esi = line index, the line holding
# paddr (filled, writing back a dirty victim first)
dc_line:
	movl %eax, %esi
	shrl $4, %esi
	andl $DC_LINES-1, %esi
	movl %edx, %ecx
	shrl $12, %ecx
	testl $1, dc_flags(,%esi,4)
	jz 1f
	cmpl %ecx, dc_tag(,%esi,4)
	je 9f
	call dc_writeback		# victim
1:	pushl %eax			# a line fill (and any write-back) stalls
	call fetch_stall		# the pipeline
	popl %eax
	pushl %edx			# fill
	pushl %edi
	pushl %ebx
	movl %ecx, dc_tag(,%esi,4)
	movl $1, dc_flags(,%esi,4)
	andl $~15, %edx
	movl %esi, %edi
	shll $4, %edi
	addl $dc_data, %edi
	movl $4, %ebx
2:	pushl %edx
	movl %edx, %eax
	call rd32
	movl %eax, (%edi)
	popl %edx
	addl $4, %edx
	addl $4, %edi
	decl %ebx
	jnz 2b
	call wb_drain
	CHARGE DC_MISS
	call rdram_refresh

	popl %ebx
	popl %edi
	popl %edx
9:	ret

# dc_writeback(esi = line): if valid and dirty, write its 16 bytes to memory
# and mark it clean
dc_writeback:
	movl dc_flags(,%esi,4), %eax
	andl $3, %eax
	cmpl $3, %eax
	jne 9f
	pushl %edx
	pushl %ecx
	pushl %edi
	pushl %ebx
	movl dc_tag(,%esi,4), %edx	# (dirty stays set: hardware keeps it)
	shll $12, %edx
	movl %esi, %eax			# + index bits 11:4 of the line
	shll $4, %eax
	andl $0xFFF, %eax
	orl %eax, %edx
	movl %esi, %edi
	shll $4, %edi
	addl $dc_data, %edi
	movl $4, %ebx
1:	pushl %edx
	movl %edx, %eax
	movl (%edi), %edx
	call wr32
	popl %edx
	addl $4, %edx
	addl $4, %edi
	decl %ebx
	jnz 1b
	CHARGE DC_WB
	popl %ebx
	popl %edi
	popl %ecx
	popl %edx
9:	ret

# dc_rd32(eax = vaddr, edx = paddr) -> eax = word
	.globl dc_rd32, dc_wr32
dc_rd32:
	pushl %esi
	pushl %edx
	call dc_line
	popl %edx
	shrl $2, %edx
	andl $3, %edx
	shll $4, %esi
	movl dc_data(%esi,%edx,4), %eax
	popl %esi
	ret
# dc_wr32(eax = vaddr, edx = paddr, ecx = value, edi = byte-lane mask)
dc_wr32:
	pushl %esi
	pushl %ecx
	pushl %edx
	call dc_line
	popl %edx
	popl %ecx
	orl $2, dc_flags(,%esi,4)	# dirty
	shrl $2, %edx
	andl $3, %edx
	shll $4, %esi
	leal dc_data(%esi,%edx,4), %esi
	andl %edi, %ecx
	notl %edi
	andl (%esi), %edi
	orl %edi, %ecx
	movl %ecx, (%esi)
	popl %esi
	ret

	.globl uc_charge
uc_charge:				# an uncached read (eax = physical): it
	pushl %eax			# waits for the write buffer, then the bus;
	call wb_drain			# 3 more cycles in the RDRAM bank the VI
	popl %eax			# is scanning (n64-systemtest "Load from
	CHARGE UC_WORD-1		# uncached (with VI enabled/disabled)"):
	testl $3, vi_regs		# median 32 cycles; refresh now and then
	jz 2f				# (mean ~33.3 VI off, 32.5 VI on); 4 more
	pushl %eax			# in the bank the VI scans
	xorl vi_regs+4, %eax
	testl $0x00F00000, %eax
	popl %eax
	jnz 1f
	CHARGE 4
1:	pushl %eax
	movl $2, %eax			# VI on: a quarter wait 2
	call rdram_refresh_n
	popl %eax
	ret
2:	pushl %eax
	movl $5, %eax			# VI off: a quarter wait 5 (mean 33.3: the
					# 32.54 and 34.07 builds both accept it)
	call rdram_refresh_n
	popl %eax
	ret

	.section .rodata
cache_cost:				# by rt field (op << 2 | cache): extra cycles
	.byte 5,4,0,0, 6,5,0,0, 6,5,0,0, 0,6,0,0	# index inv/wbinv, load tag, store tag, CDE
	.byte 5,4,0,0, 5,4,0,0, 5,4,0,0, 0,0,0,0	# hit inv, hit wbinv / fill, hit wb
	.text

# rdram_refresh: RDRAM refresh now and then holds up a line fill
# (n64-systemtest "Load Miss": median 41 cycles, mean 42.5 NTSC / 44.05
# PAL): a quarter of the fills wait 6 cycles (NTSC), a third 9 (PAL),
# chosen pseudo-randomly so deterministic loops cannot alias it.
	.bss
ref_x:	.space 4
	.text
rdram_refresh_n:			# eax = cycles a quarter of the reads wait
	pushl %edx
	pushl %eax
	movl ref_x, %eax
	imull $1103515245, %eax
	addl $12345, %eax
	movl %eax, ref_x
	shrl $16, %eax
	andl $0xFFFF, %eax
	cmpl $0x4000, %eax
	popl %eax
	jae 1f
	addl %eax, cyc_lo
	adcl $0, cyc_hi
1:	popl %edx
	ret
rdram_refresh:
	pushl %edx
	movl ref_x, %eax
	imull $1103515245, %eax
	addl $12345, %eax
	movl %eax, ref_x
	shrl $16, %eax
	andl $0xFFFF, %eax
	cmpl $0, tv_type
	je 2f
	cmpl $0x4000, %eax		# 1/4
	jae 9f
	CHARGE 6
	jmp 9f
2:	cmpl $0x5555, %eax		# 1/3
	jae 9f
	CHARGE 9
9:	popl %edx
	ret

# The uncached write buffer (n64-systemtest "4 element write-buffer"):
# up to four stores retire at once and drain one after another, UC_WORD
# cycles a word; a fifth waits for the oldest; reads drain it first.
	.bss
wb_t:	.space 16			# finish cycles (ring)
wb_head:	.space 4
wb_n:	.space 4
	.globl wb_merge
wb_merge:	.space 4
	.text
wb_purge:				# drop finished entries
1:	cmpl $0, wb_n
	je 2f
	movl wb_head, %ecx
	movl wb_t(,%ecx,4), %eax
	subl cyc_lo, %eax
	jg 2f
	incl %ecx
	andl $3, %ecx
	movl %ecx, wb_head
	decl wb_n
	jmp 1b
2:	ret
	.globl wb_push, wb_drain
wb_push:				# a store of one word
	pushl %ecx
	pushl %edx
	cmpl $0, wb_merge		# the second word of a doubleword store
	je 3f				# lengthens the same entry
	movl $0, wb_merge
	cmpl $0, wb_n
	je 3f
	movl wb_head, %ecx
	addl wb_n, %ecx
	decl %ecx
	andl $3, %ecx
	addl $8, wb_t(,%ecx,4)		# (a doubleword is one bus transfer:
					# 40 cycles; four drain within
					# n64-systemtest's 70-loop gap)
	popl %edx
	popl %ecx
	ret
3:	call wb_purge
	cmpl $4, wb_n
	jb 1f
	movl wb_head, %ecx		# full: wait for the oldest
	movl wb_t(,%ecx,4), %eax
	subl cyc_lo, %eax
	addl %eax, cyc_lo
	adcl $0, cyc_hi
	call wb_purge
1:	movl cyc_lo, %edx		# start = max(now, last finish)
	cmpl $0, wb_n
	je 2f
	movl wb_head, %ecx
	addl wb_n, %ecx
	decl %ecx
	andl $3, %ecx
	movl wb_t(,%ecx,4), %eax
	movl %eax, %ecx
	subl %edx, %ecx
	jle 2f
	movl %eax, %edx
2:	addl $UC_WORD, %edx
	movl wb_head, %ecx
	addl wb_n, %ecx
	andl $3, %ecx
	movl %edx, wb_t(,%ecx,4)
	incl wb_n
	popl %edx
	popl %ecx
	ret
wb_drain:
	pushl %ecx
	cmpl $0, wb_n
	je 1f
	movl wb_head, %ecx
	addl wb_n, %ecx
	decl %ecx
	andl $3, %ecx
	movl wb_t(,%ecx,4), %eax
	movl $0, wb_n
	subl cyc_lo, %eax
	jle 1f
	addl %eax, cyc_lo
	adcl $0, cyc_hi
1:	popl %ecx
	ret

# ------------------------------------------------------------------ CACHE

# cache_op(eax = op (rt field), edx = vaddr low, ecx = paddr or -1 for
# index operations that were not translated)
	.globl cache_op
cache_op:
	pushl %eax			# a CACHE operation stalls the pipeline
	call fetch_stall
	movl (%esp), %eax		# for a fixed time by operation
	andl $31, %eax			# (n64-systemtest "Timing: CACHE
	movzbl cache_cost(%eax), %eax	# instruction operations")
	addl %eax, cyc_lo
	adcl $0, cyc_hi
	popl %eax
	pushl %esi
	pushl %edi
	movl %edx, %esi			# vaddr
	movl %ecx, %edi			# paddr
	testl $1, %eax
	jnz .Ldcache
	shrl $2, %eax			# I-cache
	movl %esi, %edx
	shrl $5, %edx
	andl $IC_LINES-1, %edx		# line
	cmpl $0, %eax
	je .Li_inv			# Index Invalidate
	cmpl $1, %eax
	je .Li_ltag			# Index Load Tag
	cmpl $2, %eax
	je .Li_stag			# Index Store Tag
	cmpl $4, %eax
	je .Li_hinv			# Hit Invalidate
	cmpl $5, %eax
	je .Li_fill			# Fill
	cmpl $6, %eax
	je .Li_hwb			# Hit Write Back
	jmp .Lc_done
.Li_inv:				# also takes the address's physical tag
	andl $~1, ic_flags(,%edx,4)
	movl %edi, %eax
	shrl $12, %eax
	movl %eax, ic_tag(,%edx,4)
	jmp .Lc_done
.Li_ltag:
	movl ic_tag(,%edx,4), %eax
	andl $0x000FFFFF, %eax
	shll $8, %eax
	testl $1, ic_flags(,%edx,4)
	jz 1f
	orl $0x80, %eax			# PState 2: valid
1:	movl %eax, cop0+C0_TAGLO*4
	movl $0, cop0+C0_TAGHI*4
	jmp .Lc_done
.Li_stag:
	movl cop0+C0_TAGLO*4, %eax
	movl %eax, %ecx
	shrl $8, %ecx
	andl $0x000FFFFF, %ecx
	movl %ecx, ic_tag(,%edx,4)
	shrl $7, %eax			# PState bit 7: valid
	andl $1, %eax
	movl %eax, ic_flags(,%edx,4)
	jmp .Lc_done
.Li_hinv:
	call i_hit
	jne .Lc_done
	andl $~1, ic_flags(,%edx,4)
	jmp .Lc_done
.Li_fill:
	movl %edx, %eax
	movl %edi, %edx
	call ic_fill
	jmp .Lc_done
.Li_hwb:
	call i_hit
	jne .Lc_done
	pushl %ebx			# write the line's 8 words to memory
	movl %edx, %ebx
	shll $5, %ebx
	addl $ic_data, %ebx
	movl ic_tag(,%edx,4), %edi
	shll $12, %edi
	movl %esi, %eax
	andl $0xFE0, %eax
	orl %eax, %edi
	movl $8, %ecx
2:	pushl %ecx
	movl %edi, %eax
	movl (%ebx), %edx
	call wr32
	popl %ecx
	addl $4, %edi
	addl $4, %ebx
	decl %ecx
	jnz 2b
	popl %ebx
	jmp .Lc_done
# i_hit(edx = line, edi = paddr) -> ZF set when the line is valid and holds it
i_hit:	testl $1, ic_flags(,%edx,4)
	jz 1f
	movl %edi, %eax
	shrl $12, %eax
	cmpl %eax, ic_tag(,%edx,4)
	ret
1:	orl $1, %eax			# ZF clear
	ret

.Ldcache:
	shrl $2, %eax
	movl %esi, %edx
	shrl $4, %edx
	andl $DC_LINES-1, %edx
	xchgl %edx, %esi		# esi = line, edx = vaddr
	cmpl $0, %eax
	je .Ld_wbinv			# Index Write Back Invalidate
	cmpl $1, %eax
	je .Ld_ltag
	cmpl $2, %eax
	je .Ld_stag
	cmpl $3, %eax
	je .Ld_cde			# Create Dirty Exclusive
	cmpl $4, %eax
	je .Ld_hinv
	cmpl $5, %eax
	je .Ld_hwbinv
	cmpl $6, %eax
	je .Ld_hwb
	jmp .Lc_done
.Ld_wbinv:				# invalidations clear valid only; the
	testl $1, dc_flags(,%esi,4)	# dirty bit survives; a valid line
	jz .Lc_done			# takes the address's physical tag
	call dc_writeback
	andl $~1, dc_flags(,%esi,4)
	movl %edi, %eax
	shrl $12, %eax
	movl %eax, dc_tag(,%esi,4)
	jmp .Lc_done
.Ld_ltag:
	movl dc_tag(,%esi,4), %eax
	andl $0x000FFFFF, %eax
	shll $8, %eax
	testl $1, dc_flags(,%esi,4)
	jz 1f
	orl $0xC0, %eax			# PState 3: valid
1:	movl %eax, cop0+C0_TAGLO*4
	movl $0, cop0+C0_TAGHI*4
	jmp .Lc_done
.Ld_stag:
	movl cop0+C0_TAGLO*4, %eax
	movl %eax, %ecx
	shrl $8, %ecx
	andl $0x000FFFFF, %ecx
	movl %ecx, dc_tag(,%esi,4)
	testl $0x80, %eax		# PState 1x: valid (Clean and Dirty act
	jnz 3f				# alike; the dirty bit is unchanged)
	andl $~1, dc_flags(,%esi,4)	# 0x: invalid
	jmp .Lc_done
3:	orl $1, dc_flags(,%esi,4)
	jmp .Lc_done
.Ld_cde:				# Create Dirty Exclusive, as measured: a
	movl dc_tag(,%esi,4), %eax	# line already holding paddr is left
	movl %edi, %ecx			# alone; otherwise a dirty victim is
	shrl $12, %ecx			# written back and the line takes paddr,
	cmpl %ecx, %eax			# valid but (sic) not dirty
	jne 1f
	testl $1, dc_flags(,%esi,4)
	jnz .Lc_done
1:	call dc_writeback
	movl %ecx, dc_tag(,%esi,4)
	movl $1, dc_flags(,%esi,4)
	jmp .Lc_done
.Ld_hinv:
	call d_hit
	jne .Lc_done
	andl $~1, dc_flags(,%esi,4)
	jmp .Lc_done
.Ld_hwbinv:
	call d_hit
	jne .Lc_done
	call dc_writeback
	andl $~1, dc_flags(,%esi,4)
	jmp .Lc_done
.Ld_hwb:				# Hit Write Back leaves the line clean
	call d_hit
	jne .Lc_done
	call dc_writeback
	andl $~2, dc_flags(,%esi,4)
	jmp .Lc_done
d_hit:	testl $1, dc_flags(,%esi,4)
	jz 1f
	movl %edi, %eax
	shrl $12, %eax
	cmpl %eax, dc_tag(,%esi,4)
	ret
1:	orl $1, %eax
	ret
.Lc_done:
	popl %edi
	popl %esi
	ret

# dc_peek32(eax = vaddr, edx = paddr) -> eax: the word as the CPU would
# read it, without changing the cache (debug output)
	.globl dc_peek32
dc_peek32:
	pushl %esi
	movl %eax, %esi
	shrl $4, %esi
	andl $DC_LINES-1, %esi
	testl $1, dc_flags(,%esi,4)
	jz 1f
	movl %edx, %ecx
	shrl $12, %ecx
	cmpl %ecx, dc_tag(,%esi,4)
	jne 1f
	shrl $2, %edx
	andl $3, %edx
	shll $4, %esi
	movl dc_data(%esi,%edx,4), %eax
	popl %esi
	ret
1:	popl %esi
	movl %edx, %eax
	jmp rd32
