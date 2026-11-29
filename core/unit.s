# optn64 core: function-level compilation units (semi-AOT).
#
# A dispatcher miss at a KSEG0 RDRAM address compiles the whole function
# around it: a worklist walk from the entry collects block leaders (branch
# targets, fall-throughs, JAL return points, J targets inside a window
# around the entry).  The blocks are emitted in address order; edges inside
# the unit are direct x86 jumps (U_GOTO), edges leaving it chain through an
# inline lookup of the target's code (U_FAR, U_JR).  The dispatcher only
# sees cold misses, slice ends and interrupt-relevant instructions.
#
# JAL targets found while walking are queued and compiled right after the
# unit (ahead of time), so a freshly DMA'd overlay is usually compiled as a
# whole the first time it is entered.
#
# Write tracking is per 256-byte line: a store or DMA into a line that holds
# compiled code kills every unit overlapping the line; the page is
# unprotected again once none of its lines hold code.

	.include "defs.inc"
	.include "rec_kinds.inc"

	.set RDRAM_SIZE,	0x00800000
	.set MAXL,		1024		# leaders per unit
	.set MAXLBL,		2048		# leaders + local labels
	.set MAXFX,		8192		# pending jump fixups
	.set MAXQ,		512		# ahead-of-time queue
	.set MAXU,		16384		# unit registry
	.set WINDOW,		0x10000		# J targets within +-64 KiB are internal
	.set MAXINS,		8192		# discovery budget per unit
	.set AOT_BUDGET,	64		# units compiled ahead per miss
	.set JIT_RESERVE,	0x80000		# space a unit may need
	.set KSEG0,		0x80000000

	.bss
	.balign 4
lead:		.space MAXL*4		# sorted leader addresses (vaddr)
nlead:		.space 4
work:		.space MAXL*4
nwork:		.space 4
lbl_code:	.space MAXLBL*4		# code address per leader / label
nlbl:		.space 4
bend:		.space MAXL*4		# vaddr after each block's last insn
fx_p:		.space MAXFX*4
fx_l:		.space MAXFX*4
	.globl nfx
nfx:		.space 4
aotq:		.space MAXQ*4
naot:		.space 4
u_lo:		.space MAXU*4		# phys ranges of live units
u_hi:		.space MAXU*4
	.globl nunits
nunits:		.space 4
win_lo:		.space 4
win_hi:		.space 4
ninsn:		.space 4
cur:		.space 4		# leader index being compiled
br_pc:		.space 4
br_tgt:		.space 4
br_kind:	.space 4
br_lbl:		.space 4
	.globl line_code
line_code:	.space RDRAM_SIZE/256	# 1: a unit has code in this line

	.text

# ------------------------------------------------------------------ helpers

# in_ram(eax=vaddr) -> CF set if KSEG0 RDRAM
	.macro IN_RAM reg
	leal -KSEG0(\reg), %ecx
	cmpl $RDRAM_SIZE, %ecx
	.endm

# lead_find(eax=vaddr) -> eax = index or -1 (binary search)
lead_find:
	pushl %ebx
	pushl %esi
	xorl %ebx, %ebx			# lo
	movl nlead, %esi		# hi (exclusive)
1:	cmpl %esi, %ebx
	jae 3f
	leal (%ebx,%esi), %ecx
	shrl $1, %ecx
	cmpl lead(,%ecx,4), %eax
	je 4f
	jb 2f
	leal 1(%ecx), %ebx
	jmp 1b
2:	movl %ecx, %esi
	jmp 1b
3:	movl $-1, %eax
	popl %esi
	popl %ebx
	ret
4:	movl %ecx, %eax
	popl %esi
	popl %ebx
	ret

# lead_add(eax=vaddr) -- new leader inside the window: insert sorted, queue it
lead_add:
	testl $3, %eax
	jnz 9f
	cmpl win_lo, %eax
	jb 9f
	cmpl win_hi, %eax
	jae 9f
	cmpl $MAXL, nlead
	jae 9f
	pushl %eax
	call lead_find
	testl %eax, %eax
	popl %eax
	jns 9f
	pushl %ebx
	movl nlead, %ecx		# shift larger entries up
1:	testl %ecx, %ecx
	jz 2f
	movl lead-4(,%ecx,4), %ebx
	cmpl %eax, %ebx
	jb 2f
	movl %ebx, lead(,%ecx,4)
	decl %ecx
	jmp 1b
2:	movl %eax, lead(,%ecx,4)
	incl nlead
	movl nwork, %ecx
	movl %eax, work(,%ecx,4)
	incl nwork
	popl %ebx
9:	ret

# aot_add(eax=vaddr) -- remember a call target for ahead-of-time compilation
aot_add:
	IN_RAM %eax
	jae 1f
	movl naot, %ecx
	cmpl $MAXQ, %ecx
	jae 1f
	movl %eax, aotq(,%ecx,4)
	incl naot
1:	ret

# rd_insn(eax=KSEG0 vaddr) -> eax = instruction word (identity-mapped)
	.macro RD_INSN reg
	movl (\reg), \reg
	.endm

# ------------------------------------------------------------------ discovery

# scan(eax=leader) -- walk forward until the block's control transfer
scan:
	pushl %ebx
	pushl %esi
	movl %eax, %esi			# pc
	movl %eax, %ebx			# leader
.Lscan:
	cmpl %ebx, %esi
	je 1f
	movl %esi, %eax			# reached another leader: falls into it
	call lead_find
	testl %eax, %eax
	jns .Lscan_done
1:	IN_RAM %esi
	jae .Lscan_done
	incl ninsn
	cmpl $MAXINS, ninsn
	ja .Lscan_done
	movl %esi, %eax
	RD_INSN %eax
	pushl %eax
	call rec_decode
	shll $4, %eax
	movzbl op_tab+8(%eax), %ecx	# kind
	popl %edx			# insn
	cmpl $OK_NORMAL, %ecx
	jne 2f
	addl $4, %esi
	jmp .Lscan
2:	cmpl $OK_END, %ecx
	jne 3f
	leal 4(%esi), %eax		# MTC0 & co: the rest after the dispatcher
	call lead_add
	jmp .Lscan_done
3:	cmpl $OK_JX, %ecx
	je .Lscan_done
	cmpl $OK_BR, %ecx
	je 4f
	cmpl $OK_BRL, %ecx
	je 4f
	cmpl $OK_JR, %ecx
	je 6f
	# OK_J: J or JAL
	movl %edx, %eax			# target = (pc+4)[31:28] | index << 2
	andl $0x03FFFFFF, %eax
	shll $2, %eax
	leal 4(%esi), %ecx
	andl $0xF0000000, %ecx
	orl %ecx, %eax
	movl %edx, %ecx
	shrl $26, %ecx
	cmpl $3, %ecx			# JAL: callee ahead of time, return point here
	jne 5f
	call aot_add
	leal 8(%esi), %eax
	call lead_add
	jmp .Lscan_done
5:	call lead_add			# J: inside the window, part of this unit
	jmp .Lscan_done
4:	movswl %dx, %eax		# branch: target and fall-through
	leal 4(%esi,%eax,4), %eax
	call lead_add
	leal 8(%esi), %eax
	call lead_add
	jmp .Lscan_done
6:	andl $0xFC00003F, %edx		# JALR: return point
	cmpl $0x00000009, %edx
	jne .Lscan_done
	leal 8(%esi), %eax
	call lead_add
.Lscan_done:
	popl %esi
	popl %ebx
	ret

# ------------------------------------------------------------------ emission

# new_label() -> eax = label index (code address set later)
new_label:
	movl nlbl, %eax
	cmpl $MAXLBL, %eax
	jae 1f
	incl nlbl
	ret
1:	movl $MAXLBL-1, %eax		# out of labels: reuse the last (unit too big)
	ret

# emit_to(eax=target vaddr) -- leave the block for a constant target
emit_to:
	movl %eax, fv+K_ARG0*4
	movl c_n, %ecx
	movl %ecx, fv+K_CYC*4
	pushl %eax
	call lead_find
	testl %eax, %eax
	js 1f
	movl %eax, fv+K_J0*4		# inside the unit: direct jump
	addl $4, %esp
	movl $tpl_U_GOTO, %eax
	jmp emit_tpl
1:	popl %eax
	IN_RAM %eax
	jae 2f
	addl $blk_tab, %ecx		# &blk_tab[phys]
	movl %ecx, fv+K_ARG1*4
	movl $tpl_U_FAR, %eax
	jmp emit_tpl
2:	movl $tpl_U_SLOW, %eax
	jmp emit_tpl

# emit_block(eax=leader index)
emit_block:
	pushl %ebx
	pushl %esi
	movl %eax, cur
	movl lead(,%eax,4), %esi	# pc
	movl $0, c_n
	movl $0, c_cu1
.Leb:
	movl cur, %ebx
	cmpl lead(,%ebx,4), %esi
	je 1f
	movl %esi, %eax			# next leader: continue there
	call lead_find
	testl %eax, %eax
	js 1f
	movl %esi, %eax
	call emit_to
	jmp .Leb_done
1:	IN_RAM %esi
	jb 2f
	movl %esi, %eax			# left RDRAM: dispatcher
	call emit_to
	jmp .Leb_done
2:	movl %esi, c_epc
	movl %esi, %eax
	call decode_at
	movl c_op, %ecx
	movzbl 8(%ecx), %ecx
	cmpl $OK_NORMAL, %ecx
	jne 3f
	call emit_cur
	addl $4, %esi
	jmp .Leb
3:	cmpl $OK_END, %ecx
	jne 4f
	call emit_cur			# MTC0 & co: back to the dispatcher
	leal 4(%esi), %edx
	movl %edx, fv+K_ARG0*4
	movl c_n, %edx
	movl %edx, fv+K_CYC*4
	movl $tpl_X_NEXT, %eax
	call emit_tpl
	addl $4, %esi
	jmp .Leb_done
4:	cmpl $OK_JX, %ecx
	jne 5f
	call emit_cur
	movl c_n, %edx
	movl %edx, fv+K_CYC*4
	movl $tpl_X_JX, %eax
	call emit_tpl
	addl $4, %esi
	jmp .Leb_done
5:	movl %ecx, br_kind		# branches and jumps
	movl %esi, br_pc
	movl fv+K_TARGET*4, %eax
	movl %eax, br_tgt
	cmpl $0x1000FFFF, c_insn	# "b ." with a nop: idle
	jne 6f
	cmpl $0, 4(%esi)
	jne 6f
	movl %esi, fv+K_PC*4
	movl $tpl_X_IDLE, %eax
	call emit_tpl
	addl $8, %esi
	jmp .Leb_done
6:	call emit_cur			# the branch itself (bflag / link / btarget)
	cmpl $OK_BRL, br_kind		# likely: not taken skips the delay slot
	jne 7f
	call new_label
	movl %eax, br_lbl
	movl %eax, fv+K_J0*4
	movl $tpl_U_IFNOT, %eax
	call emit_tpl
7:	leal 1(%esi), %eax		# delay slot (EPC = branch | 1)
	movl %eax, c_epc
	leal 4(%esi), %eax
	call decode_at
	movl c_op, %ecx
	cmpb $OK_NORMAL, 8(%ecx)
	jne 8f
	call emit_cur
	jmp 9f
8:	incl c_n			# branch in a delay slot: treated as a nop
9:	movl br_kind, %eax
	cmpl $OK_BR, %eax
	jne 10f
	call new_label			# conditional: not taken -> fall-through
	movl %eax, br_lbl
	movl %eax, fv+K_J0*4
	movl $tpl_U_IFNOT, %eax
	call emit_tpl
	jmp 11f
10:	cmpl $OK_JR, %eax
	jne 11f
	movl c_n, %edx			# register target
	movl %edx, fv+K_CYC*4
	movl $tpl_U_JR, %eax
	call emit_tpl
	jmp 12f
11:	movl br_tgt, %eax		# taken / jump
	call emit_to
	movl br_kind, %eax
	cmpl $OK_J, %eax
	je 12f
	movl br_lbl, %eax		# not taken
	movl jit_ptr, %edx
	movl %edx, lbl_code(,%eax,4)
	leal 8(%esi), %eax
	call emit_to
12:	addl $8, %esi
.Leb_done:
	movl cur, %eax
	movl %esi, bend(,%eax,4)
	popl %esi
	popl %ebx
	ret

# ------------------------------------------------------------------ unit

# unit_compile(eax=entry vaddr, KSEG0 RDRAM) -- compile one unit
unit_compile:
	.ifdef DEBUG
	incl st_units
	.endif
	pushl %ebx
	pushl %esi
	pushl %edi
	movl %eax, %esi
	leal -WINDOW(%eax), %edx	# window, clipped to RDRAM
	cmpl $KSEG0, %edx
	jae 1f
	movl $KSEG0, %edx
1:	movl %edx, win_lo
	leal WINDOW(%eax), %edx
	cmpl $KSEG0+RDRAM_SIZE, %edx
	jbe 2f
	movl $KSEG0+RDRAM_SIZE, %edx
2:	movl %edx, win_hi
	movl $0, nlead
	movl $0, nwork
	movl $0, ninsn
	movl %esi, %eax
	call lead_add
3:	movl nwork, %ecx		# discovery
	testl %ecx, %ecx
	jz 4f
	decl %ecx
	movl %ecx, nwork
	movl work(,%ecx,4), %eax
	call scan
	jmp 3b
4:	movl nlead, %eax		# emission
	movl %eax, nlbl
	movl $0, nfx
	xorl %ebx, %ebx
5:	cmpl nlead, %ebx
	jae 6f
	movl jit_ptr, %eax		# header: the block's vaddr
	movl lead(,%ebx,4), %edx
	movl %edx, (%eax)
	addl $4, %eax
	movl %eax, jit_ptr
	movl %eax, lbl_code(,%ebx,4)
	movl %ebx, %eax
	call emit_block
	incl %ebx
	jmp 5b
6:	xorl %ebx, %ebx			# fixups: rel32 = target - P + A
7:	cmpl nfx, %ebx
	jae 8f
	movl fx_p(,%ebx,4), %edi
	movl fx_l(,%ebx,4), %eax
	movl lbl_code(,%eax,4), %eax
	addl (%edi), %eax
	subl %edi, %eax
	movl %eax, (%edi)
	incl %ebx
	jmp 7b
8:	xorl %ebx, %ebx			# entries, write tracking, registry
	movl $0xFFFFFFFF, %esi		# lo
	xorl %edi, %edi			# hi
9:	cmpl nlead, %ebx
	jae 10f
	movl lead(,%ebx,4), %eax
	subl $KSEG0, %eax
	movl lbl_code(,%ebx,4), %edx
	movl %edx, blk_tab(%eax)
	cmpl %esi, %eax
	jae 11f
	movl %eax, %esi
11:	movl bend(,%ebx,4), %edx
	subl $KSEG0, %edx
	pushl %edx
	call mark_lines			# eax=phys start, edx=phys end
	popl %edx
	cmpl %edi, %edx
	jbe 12f
	movl %edx, %edi
12:	incl %ebx
	jmp 9b
10:	movl %esi, %eax
	movl %edi, %edx
	call unit_register
	popl %edi
	popl %esi
	popl %ebx
	ret

# fixup_add(edi=P, eax=label) -- called by emit_tpl for unresolved jumps
	.globl fixup_add
fixup_add:
	movl nfx, %ecx
	cmpl $MAXFX, %ecx
	jae 1f
	movl %edi, fx_p(,%ecx,4)
	movl %eax, fx_l(,%ecx,4)
	incl nfx
1:	ret

# mark_lines(eax=phys start, edx=phys end) -- lines and pages hold code
	.globl mark_lines
mark_lines:
	pushl %ebx
	pushl %esi
	movl %eax, %ebx
	shrl $8, %ebx
	leal 255(%edx), %esi
	shrl $8, %esi
	cmpl $RDRAM_SIZE/256, %esi
	jbe 1f
	movl $RDRAM_SIZE/256, %esi
1:	cmpl %esi, %ebx
	jae 2f
	movb $1, line_code(%ebx)
	movl %ebx, %eax
	shll $8, %eax
	call code_protect
	incl %ebx
	jmp 1b
2:	popl %esi
	popl %ebx
	ret

# unit_register(eax=phys lo, edx=phys hi)
	.globl unit_register
unit_register:
	movl nunits, %ecx
	cmpl $MAXU, %ecx
	jae 1f
	movl %eax, u_lo(,%ecx,4)
	movl %edx, u_hi(,%ecx,4)
	incl nunits
	ret
1:	movl $1, jit_full		# registry full: flush at the next miss
	ret

# ------------------------------------------------------------------ dispatcher entry

# unit_entry(eax=pc in KSEG0 RDRAM) -> eax = code for pc
# Compiles the unit, then queued call targets (ahead of time).
	.globl unit_entry
unit_entry:
	pushl %ebx
	pushl %esi
	movl %eax, %esi
	cmpl $0, jit_full
	jne 1f
	movl jit_ptr, %eax
	cmpl $jit_end - JIT_RESERVE, %eax
	jb 2f
1:	movl $0, jit_full
	call jit_flush
2:	movl $0, naot
	movl %esi, %eax
	call unit_compile
	movl $AOT_BUDGET, %ebx
3:	cmpl $0, naot
	je 4f
	decl %ebx
	js 4f
	movl jit_ptr, %eax		# keep room; never flush ahead of time
	cmpl $jit_end - JIT_RESERVE, %eax
	jae 4f
	decl naot
	movl naot, %ecx
	movl aotq(,%ecx,4), %eax
	leal -KSEG0(%eax), %edx
	movl blk_tab(%edx), %ecx	# already compiled?
	testl %ecx, %ecx
	jz 5f
	cmpl %eax, -4(%ecx)
	je 3b
5:	call unit_compile
	jmp 3b
4:	movl $0, naot
	leal -KSEG0(%esi), %edx
	movl blk_tab(%edx), %eax
	popl %esi
	popl %ebx
	ret

# ------------------------------------------------------------------ invalidation

# code_write(eax=phys) -- a store reached a protected RDRAM page
	.globl code_write
code_write:
	pushl %eax
	shrl $8, %eax
	cmpb $0, line_code(%eax)
	je 1f
	call inval_line
1:	popl %eax
	ret

# inval_line(eax=line) -- kill every unit overlapping the line
inval_line:
	.ifdef DEBUG
	incl st_inval
	.endif
	pushl %ebx
	pushl %esi
	pushl %edi
	pushl %ebp
	movl %eax, %ebp
	shll $8, %ebp			# ebp = line start, line end = ebp + 256
	xorl %ebx, %ebx
1:	cmpl nunits, %ebx
	jae 3f
	movl u_lo(,%ebx,4), %eax
	movl u_hi(,%ebx,4), %edx
	cmpl %eax, %edx			# dead entry
	je 2f
	leal 256(%ebp), %ecx
	cmpl %ecx, %eax
	jae 2f
	cmpl %ebp, %edx
	jbe 2f
	leal blk_tab(%eax), %edi	# forget its entry points
	movl %edx, %ecx
	subl %eax, %ecx
	shrl $2, %ecx
	xorl %eax, %eax
	rep stosl
	movl $0, u_lo(,%ebx,4)
	movl $0, u_hi(,%ebx,4)
2:	incl %ebx
	jmp 1b
3:	movl %ebp, %eax
	shrl $8, %eax
	movb $0, line_code(%eax)
	andl $~15, %eax			# page clean again: fast stores
	xorl %ecx, %ecx
4:	cmpb $0, line_code(%eax,%ecx)
	jne 5f
	incl %ecx
	cmpl $16, %ecx
	jb 4b
	shll $8, %eax
	call code_unprotect
5:	popl %ebp
	popl %edi
	popl %esi
	popl %ebx
	ret

# code_range_written(eax=dram start, ecx=length) -- DMA into RDRAM
	.globl code_range_written
code_range_written:
	pushl %ebx
	pushl %esi
	testl %ecx, %ecx
	jz 3f
	leal -1(%eax,%ecx), %esi
	cmpl $RDRAM_SIZE, %esi
	jb 0f
	movl $RDRAM_SIZE-1, %esi
0:	shrl $8, %esi			# last line
	movl %eax, %ebx
	shrl $8, %ebx			# first line
1:	cmpl %esi, %ebx
	ja 3f
	cmpl $RDRAM_SIZE/256, %ebx
	jae 3f
	cmpb $0, line_code(%ebx)
	je 2f
	movl %ebx, %eax
	call inval_line
2:	incl %ebx
	jmp 1b
3:	popl %esi
	popl %ebx
	ret

# unit_reset -- forget all units (code cache flush)
	.globl unit_reset
unit_reset:
	pushl %edi
	movl $0, nunits
	movl $line_code, %edi
	movl $RDRAM_SIZE/256/4, %ecx
	xorl %eax, %eax
	rep stosl
	popl %edi
	ret

	.bss
	.globl jit_full
jit_full:	.space 4
