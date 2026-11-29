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
	.set MAXLBL,		4096		# leaders + local labels
	.set MAXFX,		8192		# pending jump fixups
	.set MAXQ,		512		# ahead-of-time queue
	.set WINDOW,		0x10000		# J targets within +-64 KiB are internal
	.set MAXINS,		8192		# discovery budget per unit
	.set AOT_BUDGET,	64		# units compiled ahead per miss
	.set JIT_RESERVE,	0x80000		# space a unit may need
	.set KSEG0,		0x80000000

	.bss
	.balign 4
	.globl lead, nlead
lead:		.space MAXL*4		# sorted leader addresses (vaddr)
lmap:		.space 2*WINDOW/4*2	# per window word: leader index + 1
nlead:		.space 4
work:		.space MAXL*4
nwork:		.space 4
lbl_code:	.space MAXLBL*4		# code address per leader / label
ent_code:	.space MAXL*4		# entry stub per leader (blk_tab)
fb_lead:	.space MAXL*4		# blocks needing a fallback copy
	.globl blk_out, la_tab, la_n, la_base
blk_in:		.space MAXL*4		# liveness: GPRs live at block entry / exit
blk_out:	.space MAXL*4
blk_gen:	.space MAXL*4
blk_kill:	.space MAXL*4
blk_s1:		.space MAXL*4		# successors: leader index, -1 exit, -2 none
blk_s2:		.space MAXL*4
blk_depth:	.space MAXL*4		# loop nesting (from back edges)
blk_brl:	.space MAXL*4		# ends in a likely branch (slot may not run)
	.globl blk_fout, fla_tab
blk_fin:	.space MAXL*4		# FPR liveness (32-bit views by number)
blk_fout:	.space MAXL*4
blk_fgen:	.space MAXL*4
blk_fkill:	.space MAXL*4
fla_tab:	.space BWMAX*4		# FPRs live after each instruction
	.set BWMAX, 1024
bw_use:		.space BWMAX*4		# one block walk: per instruction
bw_def:		.space BWMAX*4
bw_word:	.space BWMAX*4
	.set UTMAX, 16384		# the unit decoded once: all its blocks' words
ut_word:	.space UTMAX*4
ut_use:		.space UTMAX*4
ut_def:		.space UTMAX*4
ut_n:		.space 4
blk_first:	.space MAXL*4		# first entry of each block in ut_*
blk_n:		.space MAXL*4
uw_end:		.space 4
bw_n:		.space 4
bw_s1:		.space 4
bw_s2:		.space 4
bw_kind:	.space 4
la_tab:		.space BWMAX*4		# live after each instruction of the block
la_n:		.space 4
la_base:	.space 4
uf_end:		.space 4
uf_gen:		.space 4
uf_kill:	.space 4
fb_lbl:		.space MAXL*4		# and its label
nfb:		.space 4
nlbl:		.space 4
bend:		.space MAXL*4		# vaddr after each block's last insn
fx_p:		.space MAXFX*4
fx_l:		.space MAXFX*4
	.globl nfx
nfx:		.space 4
aotq:		.space MAXQ*4
naot:		.space 4
win_lo:		.space 4
win_hi:		.space 4
ninsn:		.space 4
	.globl cur
cur:		.space 4		# leader index being compiled
br_pc:		.space 4
br_tgt:		.space 4
br_kind:	.space 4
br_lbl:		.space 4

	.text

# ------------------------------------------------------------------ helpers

# in_ram(eax=vaddr) -> CF set if KSEG0 RDRAM
	.macro IN_RAM reg
	leal -KSEG0(\reg), %ecx
	cmpl rdram_eff, %ecx		# (4 MiB without the Expansion Pak)
	.endm

# lead_find(eax=vaddr) -> eax = leader index or -1, O(1): lmap holds, per
# word of the unit's window, 0 (no leader), index + 1, or 0xFFFF while
# discovery is still inserting (then any non-negative answer will do)
lead_find:
	subl win_lo, %eax
	cmpl $2*WINDOW, %eax
	jae 1f
	testl $3, %eax
	jnz 1f
	shrl $1, %eax			# (word index * 2: lmap entries are 16-bit)
	movzwl lmap(%eax), %eax
	decl %eax			# 0 -> -1; index + 1 -> index
	ret
1:	movl $-1, %eax
	ret

# lmap_set(eax=vaddr inside the window, edx=value)
lmap_set:
	subl win_lo, %eax
	shrl $1, %eax
	movw %dx, lmap(%eax)
	ret

# lmap_index -- after discovery: the final leader indices
lmap_index:
	xorl %ecx, %ecx
1:	cmpl nlead, %ecx
	jae 2f
	movl lead(,%ecx,4), %eax
	leal 1(%ecx), %edx
	call lmap_set
	incl %ecx
	jmp 1b
2:	ret

# lmap_clear -- the unit is done: no leaders in the map again
lmap_clear:
	xorl %ecx, %ecx
	xorl %edx, %edx
1:	cmpl nlead, %ecx
	jae 2f
	movl lead(,%ecx,4), %eax
	call lmap_set
	incl %ecx
	jmp 1b
2:	ret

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
	pushl %eax
	movl $0xFFFF, %edx		# a leader (index once discovery is done)
	call lmap_set
	popl %eax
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
	.ifdef DEBUG
	incl st_ci
	.endif
	cmpl $MAXINS, ninsn
	ja .Lscan_done
	movl %esi, %eax
	RD_INSN %eax
	call opt_count
	pushl %eax
	call rec_decode
	shll $4, %eax
	movzbl op_tab+8(%eax), %ecx	# kind
	popl %edx			# insn
	cmpl $OK_NORMAL, %ecx
	jne 2f
	addl $4, %esi
	jmp .Lscan
2:	cmpl $OK_BR, %ecx		# branches and jumps: their delay slot too
	jb 16f
	cmpl $OK_JR, %ecx
	ja 16f
	leal 4(%esi), %ecx
	IN_RAM %ecx
	jae 16f
	pushl %eax
	movl 4(%esi), %eax
	call opt_count
	popl %eax
16:	movzbl op_tab+8(%eax), %ecx	# kind again
	cmpl $OK_END, %ecx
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
	.globl new_label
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
	pushl %eax
	call opt_flush			# edges see every register in gpr[]
	popl %eax
	movl $2, o_tcat
	call 1f
	movl $0, o_tcat
	ret
1:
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
	.ifndef NO_LINK
	jmp opt_far			# linked on first use
	.endif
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
	movl %esi, c_blk
	movl $0, c_n
	HZERO
	movl $0, c_cu1
	call opt_block_start
	cmpl $0, opt_fb			# a hooked function's entry: native code
	jne 1f
	pushl hook_kind
	pushl unit_epc
	cmpl unit_epc, %esi		# (the unit's entry: hle_probe decided)
	je 3f
	movl %esi, unit_epc		# any other leader: a known routine here?
	movl $0, hook_kind
	call hle_match
3:	movl hook_kind, %eax
	movl %eax, blk_hook
	popl unit_epc
	popl hook_kind
	cmpl $0, blk_hook
	je 1f
	pushl hook_kind
	movl blk_hook, %eax
	movl %eax, hook_kind
	call hle_emit
	popl hook_kind			# -> eax: rel32 of "declined", or 0
	testl %eax, %eax
	jnz 2f
	addl $4, %esi
	jmp .Leb_done
2:	call patch_here			# declined: the original code follows
1:	movl cur, %eax			# what is live after each instruction
	call block_la
	movl cur, %eax
	call block_fla
	cmpl $0, opt_fb			# base checks (not in a fallback copy)
	jne .Leb
	call block_prescan
	call opt_guards			# -> eax = its fallback label, or -1
	movl %eax, %edx
	testl %eax, %eax
	js .Leb
	movl nfb, %ecx			# compile the fallback copy at the unit end
	cmpl $MAXL, %ecx
	jae .Leb
	movl cur, %eax
	movl %eax, fb_lead(,%ecx,4)
	movl %edx, fb_lbl(,%ecx,4)
	incl nfb
.Leb:
	movl cur, %ebx
	cmpl lead(,%ebx,4), %esi
	je 1f
	movl %esi, %eax			# next leader: continue there
	call lead_find
	testl %eax, %eax
	js 1f
	movl %esi, %edx
	call opt_goto
	jmp .Leb_done
1:	IN_RAM %esi
	jb 2f
	movl %esi, %eax			# left RDRAM: dispatcher
	call emit_to
	jmp .Leb_done
2:	call try_fuse			# multi-instruction patterns
	testl %eax, %eax
	jz 13f
	leal (%esi,%eax,4), %esi
	jmp .Leb
13:	movl %esi, c_epc
	movl %esi, %eax
	call decode_at
	movl c_op, %ecx
	movzbl 8(%ecx), %ecx
	cmpl $OK_NORMAL, %ecx
	jne 3f
	call emit_insn
	addl $4, %esi
	jmp .Leb
3:	cmpl $OK_END, %ecx
	jne 4f
	call emit_tpl_insn		# MTC0 & co: back to the dispatcher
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
	call emit_tpl_insn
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
	cmpl $0, 4(%esi)		# "b ." / "j ." with a nop: idle
	jne 6f
	cmpl $0x1000FFFF, c_insn
	je 15f
	cmpl $OK_J, br_kind
	jne 6f
	cmpl %esi, br_tgt
	jne 6f
	movl c_insn, %eax
	shrl $26, %eax
	cmpl $2, %eax			# J, not JAL
	jne 6f
15:	call opt_flush
	movl %esi, fv+K_PC*4
	movl $tpl_X_IDLE, %eax
	call emit_tpl
	addl $8, %esi
	jmp .Leb_done
6:
	.ifndef NO_INLINE
	call try_inline			# jal to a tiny library routine: in place
	testl %eax, %eax
	jnz 12f
	.endif
	call try_fbranch		# compare branches and j: fused edges
	testl %eax, %eax
	jnz 12f
	call emit_tpl_insn		# the branch itself (bflag / link / btarget)
	cmpl $OK_BRL, br_kind		# likely: not taken skips the delay slot
	jne 7f
	call new_label
	movl %eax, br_lbl
	movl %eax, fv+K_J0*4
	movl $tpl_U_IFNOT, %eax
	call emit_tpl
7:	leal 4(%esi), %eax		# delay slot done by a fused epilogue?
	cmpl fuse_skip, %eax
	jne 14f
	movl $0, fuse_skip
	incl c_n
	jmp 9f
14:	leal 1(%esi), %eax		# delay slot (EPC = branch | 1)
	movl %eax, c_epc
	leal 4(%esi), %eax
	call decode_at
	movl c_op, %ecx
	cmpb $OK_NORMAL, 8(%ecx)
	jne 8f
	call emit_insn
	jmp 9f
8:	incl c_n			# branch in a delay slot: treated as a nop
9:	call opt_flush
	movl br_kind, %eax
	cmpl $OK_BR, %eax
	jne 10f
	call new_label			# conditional: not taken -> fall-through
	movl %eax, br_lbl
	movl %eax, fv+K_J0*4
	movl $2, o_tcat
	movl $tpl_U_IFNOT, %eax
	call emit_tpl
	movl $0, o_tcat
	jmp 11f
10:	cmpl $OK_JR, %eax
	jne 11f
	movl c_n, %edx			# register target
	movl %edx, fv+K_CYC*4
	movl $2, o_tcat
	movl $tpl_U_JR, %eax
	call emit_tpl
	movl $0, o_tcat
	jmp 12f
11:	HPUSH				# both exits share the path so far
	movl br_tgt, %eax		# taken / jump
	call emit_to
	HPOP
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


# block_prescan(esi=leader) -- feed the block's instructions (to its control
# transfer and delay slot, or the next leader) to opt_pre_insn
block_prescan:
	pushl %ebx
	pushl %esi
	call opt_pre_reset
	movl cur, %eax
	movl blk_first(,%eax,4), %esi
	movl blk_n(,%eax,4), %ebx
	addl %esi, %ebx
1:	cmpl %ebx, %esi
	jae 9f
	movl ut_word(,%esi,4), %eax
	call opt_pre_insn
	incl %esi
	jmp 1b
9:	popl %esi
	popl %ebx
	ret

# ------------------------------------------------------------------ OS HLE
# A function that only runs cache instructions, ALU work on temporaries
# ($at, $t0-$t9) and branches inside itself, and leaves only by jr $ra
# (osInvalDCache, osInvalICache, osWritebackDCache[All] in every libultra
# version) has no effect here: its entry returns at once.

	.set TEMPS, (1 << 1) | (0xFF << 8) | (3 << 24)
	.bss
	.data				# code cache limits (the DOS core lowers
	.globl jit_lim_res, cold_lim_res	# them to its memory)
	.globl JIT_RESERVE_V
jit_lim_res:	.long jit_end - JIT_RESERVE
cold_lim_res:	.long jitc_end - JIT_RESERVE
	.set JIT_RESERVE_V, JIT_RESERVE
	.bss
	.globl hook_kind, unit_epc
hook_kind:	.space 4		# 0 none, 1 return at once
blk_hook:	.space 4		# the hook of the block being compiled
unit_epc:	.space 4		# the unit's entry
hp_cache:	.space 4
	.macro T_MARK n			# (compile phase timers: DEBUG + PHASES)
	.ifdef DEBUG
	.ifdef PHASES
	pushl %eax
	pushl %edx
	RDTSC				# (PHASES: needs a TSC)
	pushl %eax
	subl ph_t0, %eax
	addl %eax, st_ph+4*\n
	popl ph_t0
	popl %edx
	popl %eax
	.endif
	.endif
	.endm
	.ifdef DEBUG
	.globl st_ph
st_ph:		.space 8*4
ph_t0:		.space 4
	.globl st_hle, st_cc, st_ci
st_hle:		.space 4
st_cc:		.space 8		# host cycles spent compiling units
st_ci:		.space 4		# guest instructions they cover
cc_t0:		.space 8
	.endif
	.text

# hle_probe -- after discovery: set hook_kind for the unit at unit_epc
hle_probe:
	pushl %ebx
	pushl %esi
	pushl %edi
	movl $0, hook_kind
	movl $0, hp_cache
	xorl %edi, %edi			# every block of the unit
1:	cmpl nlead, %edi
	jae 8f
	movl lead(,%edi,4), %esi
2:	cmpl lead(,%edi,4), %esi
	je 3f
	movl %esi, %eax			# next leader: block done
	call lead_find
	testl %eax, %eax
	jns 7f
3:	IN_RAM %esi
	jae 20f
	movl (%esi), %eax
	call hp_plain
	jnc 4f
	addl $4, %esi
	jmp 2b
4:	movl (%esi), %eax		# a control transfer: its delay slot
	call hp_ctl
	jc 20f
	leal 4(%esi), %ecx
	IN_RAM %ecx
	jae 20f
	movl 4(%esi), %eax
	call hp_plain
	jnc 20f
7:	incl %edi
	jmp 1b
8:	cmpl $0, hp_cache		# all fine, and it touches the caches
	je 20f
	movl $1, hook_kind
	.ifdef DEBUG
	incl st_hle
	.endif
	jmp 9f
20:	call hle_match			# else: a known routine by its words?
9:
	.ifdef HPDEBUG
	cmpl $0x80062740, unit_epc
	jne 10f
	DMSG "probe "
	DHEX unit_epc
	DMSG " at "
	DHEX %esi
	DMSG " kind "
	DHEX hook_kind
	DMSG " nlead "
	DHEX nlead
	DNL
10:
	.endif
	popl %edi
	popl %esi
	popl %ebx
	ret

# hp_plain(eax=insn) -> CF set if allowed in a no-op function body
hp_plain:
	testl %eax, %eax		# nop
	jz 8f
	movl %eax, %ecx
	shrl $26, %ecx
	cmpl $0x2F, %ecx		# cache
	jne 1f
	movl $1, hp_cache
	jmp 8f
1:	pushl %eax
	call ud_pure			# only writes its destination
	popl %eax
	jnc 9f
	call insn_dest
	testl %eax, %eax
	jz 8f
	btl %eax, tmp_mask
	ret				# CF = a temporary
8:	stc
	ret
9:	clc
	ret

# hp_ctl(eax=insn at esi) -> CF set if not acceptable: compare branches and
# j must stay inside the unit, jr only $ra
hp_ctl:
	cmpl $0x03E00008, %eax		# jr $ra
	je 8f
	movl %eax, %ecx
	shrl $26, %ecx
	cmpl $2, %ecx			# j
	jne 1f
	andl $0x03FFFFFF, %eax
	shll $2, %eax
	leal 4(%esi), %edx
	andl $0xF0000000, %edx
	orl %edx, %eax
	jmp 5f
1:	pushl %eax
	call br_kind_of			# beq bne blez bgtz bltz bgez (+ likely)
	testl %eax, %eax
	popl %eax
	jz 9f
	movswl %ax, %eax
	leal 4(%esi,%eax,4), %eax
	call lead_find
	testl %eax, %eax
	js 9f
	leal 8(%esi), %eax		# fall-through inside too
5:	call lead_find
	testl %eax, %eax
	js 9f
8:	clc
	ret
9:	stc
	ret

	.section .rodata
tmp_mask:	.long TEMPS
	.text

# hle_emit -- the hooked entry (cache written back): charge a token 8
# cycles and return through the jr $ra path
hle_emit:
	movl hook_kind, %eax
	movl hle_cyc(,%eax,4), %eax
	movl %eax, c_n
	call opt_flush
	cmpl $1, hook_kind
	jne 1f
	movl $31, %eax
	xorl %edx, %edx
	call opt_jr
	xorl %eax, %eax
	ret
1:	movl hook_kind, %eax		# a native routine: call it, return if done
	movl hle_host(,%eax,4), %ecx	# (its own host instructions, estimated)
	addl %ecx, c_host
	addl %ecx, c_cat+12
	.ifdef PROFILE			# Yay0: a record it adds its own work to
	cmpl $6, %eax
	jne 3f
	pushl %eax
	HPUSH
	movl $0, c_n
	HZERO
	movl $1, c_host
	movl $0, fv+K_CYC*4
	call prof_new
	movl %eax, yay0_rec
	HPOP
	popl %eax
3:
	.endif
	btl %eax, hle_epc_kinds		# natives that need their entry:
	jnc 4f				# movl $entry, hle_epc
	movl unit_epc, %eax
	call opt_hle_epc
	movl hook_kind, %eax
4:	movl hle_fn(,%eax,4), %eax
	call opt_hle_call		# -> eax = rel32 of its "declined" jz
	pushl %eax
	movl hook_kind, %eax		# 2: it left for pc (thread switch,
	btl %eax, hle_epc_kinds		# a Status write): exit at pc
	jnc 5f
	call opt_hle_switch		# cmpl $2, %eax ; je (cold) exit at pc
5:
	cmpl $4, hook_kind		# dispatch, yield, exception: exit at pc
	je 2f
	cmpl $5, hook_kind
	je 2f
	cmpl $7, hook_kind
	je 2f
	movl $31, %eax			# a leaf routine: return
	xorl %edx, %edx
	call opt_jr
	popl %eax
	ret
2:	movl c_n, %edx			# thread switch: the helper set pc
	movl %edx, fv+K_CYC*4
	movl $tpl_X_JX, %eax
	call emit_tpl
	popl %eax
	ret

# rmask(eax=insn) -> eax without what a link changes: j/jal targets,
# lui/addiu/ori immediates, load/store offsets (tools/hlesig.py agrees)
rmask:
	movl %eax, %ecx
	shrl $26, %ecx
	cmpl $2, %ecx
	je 1f
	cmpl $3, %ecx
	je 1f
	cmpl $0x09, %ecx
	je 2f
	cmpl $0x0D, %ecx
	je 2f
	cmpl $0x0F, %ecx
	je 2f
	cmpl $0x20, %ecx
	jae 2f
	ret
1:	andl $0xFC000000, %eax
	ret
2:	andl $0xFFFF0000, %eax
	ret

# hle_match -- the unit's entry starts with a known routine's words?
hle_match:
	pushl %esi
	pushl %edi
	movl $hle_sigs, %esi
1:	movl (%esi), %eax		# kind
	testl %eax, %eax
	jz 9f
	movl 4(%esi), %ecx		# words
	leal 8(%esi), %edx
	movl unit_epc, %edi
	leal -KSEG0(%edi), %eax
	shll $2, %ecx
	addl %ecx, %eax
	shrl $2, %ecx
	cmpl rdram_eff, %eax
	ja 4f
2:	movl (%edi), %eax
	testl $0x80000000, (%esi)	# masked entry: relocations ignored
	jz 3f
	pushl %ecx
	call rmask
	popl %ecx
3:	cmpl (%edx), %eax
	jne 4f
	addl $4, %edi
	addl $4, %edx
	decl %ecx
	jnz 2b
	movl (%esi), %eax		# match
	andl $0x7FFFFFFF, %eax
	movl %eax, hook_kind
	movl 4(%esi), %eax		# (its length, for try_inline)
	movl %eax, hle_mw
	.ifdef DEBUG
	incl st_hle
	.endif
	jmp 9f
4:	movl 4(%esi), %ecx		# next entry
	leal 8(%esi,%ecx,4), %esi
	jmp 1b
9:	cmpl $0, hook_kind		# thread switching, by its shape
	jne 12f
	cmpl $0, hle_sigonly
	jne 12f
	movl unit_epc, %eax
	.ifdef NO_HDISP
	jmp 10f
	.endif
	call match_dispatch
	jc 10f
	movl $4, hook_kind
	jmp 11f
10:	movl unit_epc, %eax
	.ifdef NO_HYIELD
	jmp 13f
	.endif
	call match_yield
	jc 13f
	movl $5, hook_kind
	jmp 11f
13:	movl unit_epc, %eax		# __osException's entry
	.ifdef NO_HEXC
	jmp 12f
	.endif
	call match_exc
	jc 12f
	movl $7, hook_kind
11:
	.ifdef DEBUG
	incl st_hle
	.endif
12:	popl %edi
	popl %esi
	ret

# ------------------------------------------------------------------ inline calls
# A jal whose target is one of a few tiny library routines (sqrtf, a
# "return a global" getter, IDO's 64-bit shift helpers, libultra's sins /
# coss) is compiled in place (opt.s opt_inl_*): link, delay slot, write-back,
# the routine's work, its guest instructions added to the block's count,
# then the edge to the return point.  The unit depends on the routine's
# words (codetrack.s unit_dep): writing them kills it like its own code.
# FPU work checks Status.CU1 first and else makes the ordinary call (the
# routine raises Coprocessor Unusable itself).

	.bss
inl_kind:	.space 4		# 1..8 opt.s snippets, 0x100 + k: hooked kind k
hle_mw:		.space 4		# hle_match: words of the signature matched
hle_sigonly:	.space 4		# hle_match: signatures only
inl_cyc:	.space 4		# guest instructions of the routine
inl_par:	.space 4		# the snippet's patched value
inl_ng:		.space 4		# ranges the routine's words span (2 at most)
inl_ga:		.space 2*4
inl_gw:		.space 2*4		# (ends)
	.set INLD, 64
inl_nd:		.space 4		# the unit's: guest lo, hi
inl_dl:		.space INLD*4
inl_dh:		.space INLD*4
	.text

	.data
	.balign 4
	# IDO 64-bit shift helpers: word 6 is the shift (dsrlv / dsrav / dsllv)
inl_shx:	.long 0xafa40000, 0xafa50004, 0xafa60008, 0xafa7000c, 0xdfaf0008
	.long 0xdfae0000, 0x01ee1016, 0x0002183c, 0x0003183f, 0x03e00008
	.long 0x0002103f
	# libultra sins (OoT's build), masked (rmask): the table is at the
	# second lui / lh pair (words 16, 18), the first (10, 13) is it + 0x7fe
inl_sins:	.long 0x308effff, 0x000e7902, 0x31f8ffff, 0x33190400, 0xafa40000
	.long 0x13200008, 0x03001025, 0x330803ff, 0x00084840, 0x00095023
	.long 0x3c030000, 0x006a1821, 0x10000006, 0x84630000, 0x304b03ff
	.long 0x000b6040, 0x3c030000, 0x006c1821, 0x84630000, 0x304d0800
	.long 0x11a00005, 0x00601025, 0x00031023, 0x00027400, 0x03e00008
	.long 0x000e1403, 0x03e00008, 0x00000000
	# __osRestoreInt, __osDisableInt (two SDK generations; the newer
	# masked: its globals)
inl_rint:	.long 0x40086000, 0x01044025, 0x40886000, 0x00000000, 0x00000000
	.long 0x03e00008, 0x00000000
inl_dint:	.long 0x40086000, 0x2401fffe, 0x01014824, 0x40896000, 0x31020001
	.long 0x00000000, 0x03e00008, 0x00000000
inl_dint2:	.long 0x3c0a0000, 0x254a0000, 0x8d4b0000, 0x316bff00, 0x40086000
	.long 0x24010000, 0x01014824, 0x40896000, 0x31020001, 0x8d480000
	.long 0x3108ff00, 0x110b000e, 0x3c0a0000, 0x254a0000, 0x8d490000
	.long 0x312aff00, 0x01485024, 0x3c010000, 0x34210000, 0x01214824
	.long 0x012a4825, 0x24010000, 0x01214824, 0x40896000, 0x00000000
	.long 0x00000000, 0x03e00008, 0x00000000
	# PM's (GCC) sins, masked (j, the table's lui / lhu), and coss
inl_sinp:	.long 0x3084ffff, 0x00042102, 0x30820400, 0x10400004, 0x00802821
	.long 0x00041027, 0x08000000, 0x304203ff, 0x308203ff, 0x00021040
	.long 0x3c030000, 0x00621821, 0x94630000, 0x30a20800, 0x14400003
	.long 0x00031023, 0x08000000, 0x00031400, 0x00021400, 0x03e00008
	.long 0x00021403
inl_cosp:	.long 0x27bdffe8, 0xafbf0010, 0x24844000, 0x0c000000, 0x3084ffff
	.long 0x00021400, 0x8fbf0010, 0x00021403, 0x03e00008, 0x27bd0018
	# coss: sins (a0 + 0x4000) through a frame (exact words; 6 is the jal)
inl_coss:	.long 0x27bdffe8, 0xafa40018, 0x00802825, 0x24a44000, 0xafbf0014
	.long 0x308effff, 0x0c000000, 0x01c02025, 0x8fbf0014, 0x27bd0018
	.long 0x03e00008, 0x00000000
	.text

# inl_range(eax=guest address, edx=bytes) -- the routine's words there
inl_range:
	movl inl_ng, %ecx
	movl %eax, inl_ga(,%ecx,4)
	addl %edx, %eax
	movl %eax, inl_gw(,%ecx,4)
	incl inl_ng
	ret

# inl_words(esi=guest code, edi=table, ecx=words, edx=1: masked) -> ZF set
# if they match
inl_words:
	pushl %ebx
	xorl %ebx, %ebx
1:	movl (%esi,%ebx,4), %eax
	testl %edx, %edx
	jz 2f
	pushl %ecx
	call rmask
	popl %ecx
2:	cmpl (%edi,%ebx,4), %eax
	jne 9f
	incl %ebx
	cmpl %ecx, %ebx
	jb 1b
	xorl %eax, %eax			# ZF
9:	popl %ebx
	ret

# inl_sins_at(esi=guest code) -> CF clear and inl_par = table if libultra's
# sins is there (table 4-aligned in RDRAM); adds its range
inl_sins_at:
	pushl %edi
	movl $inl_sins, %edi
	movl $28, %ecx
	movl $1, %edx
	call inl_words
	jne 9f
	cmpl $0xafa40000, 4*4(%esi)	# (sw a0, 0(sp) exactly)
	jne 9f
	movl 16*4(%esi), %edx		# table = hi(16) + sext(lo(18))
	movl 18*4(%esi), %ecx
	shll $16, %edx
	movswl %cx, %ecx
	addl %ecx, %edx
	movl 10*4(%esi), %eax		# the other pair: table + 0x7fe
	movl 13*4(%esi), %ecx
	shll $16, %eax
	movswl %cx, %ecx
	addl %ecx, %eax
	subl $0x7FE, %eax
	cmpl %edx, %eax
	jne 9f
	testl $3, %edx
	jnz 9f
	leal -0x80000000+0x800(%edx), %eax
	cmpl rdram_eff, %eax
	jae 9f
	movl %edx, inl_par
	movl %esi, %eax
	movl $28*4, %edx
	call inl_range
	clc
	popl %edi
	ret
9:	stc
	popl %edi
	ret

# inl_jtarget(eax=address, edx=j word at esi..) -> ZF set if it jumps there
inl_jtarget:
	andl $0x03FFFFFF, %edx
	shll $2, %edx
	movl %esi, %ecx
	andl $0xF0000000, %ecx
	orl %ecx, %edx
	cmpl %eax, %edx
	ret

# inl_sinsp_at(esi=guest code) -> CF clear, inl_par = table (lui 10 +
# lhu 12) if PM's sins is there; adds its range
inl_sinsp_at:
	pushl %edi
	movl $inl_sinp, %edi
	movl $21, %ecx
	movl $1, %edx
	call inl_words
	jne 9f
	leal 9*4(%esi), %eax		# its two j: inside it
	movl 6*4(%esi), %edx
	call inl_jtarget
	jne 9f
	leal 19*4(%esi), %eax
	movl 16*4(%esi), %edx
	call inl_jtarget
	jne 9f
	movl 10*4(%esi), %edx
	movl 12*4(%esi), %ecx
	shll $16, %edx
	movswl %cx, %ecx
	addl %ecx, %edx
	testl $3, %edx
	jnz 9f
	leal -0x80000000+0x800(%edx), %eax
	cmpl rdram_eff, %eax
	jae 9f
	movl %edx, inl_par
	movl %esi, %eax
	movl $21*4, %edx
	call inl_range
	clc
	popl %edi
	ret
9:	stc
	popl %edi
	ret

# inl_match(eax=target) -> eax = kind (0: none); inl_cyc, inl_par, ranges
inl_match:
	pushl %esi
	pushl %edi
	movl $0, inl_ng
	movl %eax, %esi
	testl $3, %esi
	jnz 8f
	leal -KSEG0+0x100(%esi), %eax
	cmpl rdram_eff, %eax
	jae 8f
	movl (%esi), %eax
	cmpl $0x03E00008, %eax		# sqrtf: jr ra ; sqrt.s f0, f12
	jne 2f
	cmpl $0x46006004, 4(%esi)
	jne 8f
	movl $2, inl_cyc
	movl %esi, %eax
	movl $8, %edx
	call inl_range
	movl $1, %eax
	jmp 9f
2:	shrl $16, %eax			# lui v0, hi ; jr ra ; lw v0, lo(v0)
	cmpl $0x3C02, %eax
	jne 3f
	cmpl $0x03E00008, 4(%esi)
	jne 8f
	movl 8(%esi), %eax
	shrl $16, %eax
	cmpl $0x8C42, %eax
	jne 8f
	movl (%esi), %edx
	movl 8(%esi), %ecx
	shll $16, %edx
	movswl %cx, %ecx
	addl %ecx, %edx
	testl $3, %edx			# an aligned RDRAM word
	jnz 8f
	leal -KSEG0+4(%edx), %eax
	cmpl rdram_eff, %eax
	ja 8f
	movl %edx, inl_par
	movl $3, inl_cyc
	movl %esi, %eax
	movl $12, %edx
	call inl_range
	movl $2, %eax
	jmp 9f
3:	movl $inl_rint, %edi		# __osRestoreInt
	movl $7, %ecx
	xorl %edx, %edx
	call inl_words
	jne 33f
	movl $7, inl_cyc
	movl $7*4, %ecx
	movl $11, %eax
	jmp 35f
33:	movl $inl_dint, %edi		# __osDisableInt, older SDK
	movl $8, %ecx
	xorl %edx, %edx
	call inl_words
	jne 34f
	movl $8, inl_cyc
	movl $8*4, %ecx
	movl $10, %eax
	jmp 35f
34:	movl $inl_dint2, %edi		# newer: masked (__OSGlobalIntMask,
	movl $28, %ecx			# __osRunningThread)
	movl $1, %edx
	call inl_words
	jne 36f
	cmpl $0x2401fffe, 5*4(%esi)	# (addiu at, $0, -2 exactly)
	jne 36f
	movl $15, inl_cyc		# (its usual path: the mask unchanged)
	movl $28*4, %ecx
	movl $9, %eax
35:	pushl %eax
	movl %ecx, %edx
	movl %esi, %eax
	call inl_range
	popl %eax
	jmp 9f
36:	cmpl $0xafa40000, (%esi)	# IDO 64-bit shifts
	jne 4f
	movl 6*4(%esi), %eax
	pushl %eax
	movl %eax, %ecx
	andl $~3, %ecx
	cmpl $0x01ee1014, %ecx
	jne 31f
	movl (%esp), %ecx
	movl %ecx, inl_shx+6*4		# (compare word 6 as found)
	movl $inl_shx, %edi
	movl $11, %ecx
	xorl %edx, %edx
	call inl_words
	popl %eax
	jne 8f
	andl $3, %eax			# 2 dsrlv, 3 dsrav, 0 dsllv
	movl $5, %ecx
	cmpl $0, %eax
	je 32f
	movl $3, %ecx
	cmpl $2, %eax
	je 32f
	movl $4, %ecx
	cmpl $3, %eax
	je 32f
	jmp 8f
31:	popl %eax
	jmp 8f
32:	pushl %ecx
	movl $11, inl_cyc
	movl %esi, %eax
	movl $11*4, %edx
	call inl_range
	popl %eax
	jmp 9f
4:	movl %esi, %eax			# PM's sins
	call inl_sinsp_at
	jc 41f
	movl $17, inl_cyc
	movl $12, %eax
	jmp 9f
41:	movl $inl_cosp, %edi		# PM's coss (exact but its jal)
	movl $3, %ecx
	xorl %edx, %edx
	call inl_words
	jne 42f
	addl $4*4, %esi
	addl $4*4, %edi
	movl $6, %ecx
	call inl_words
	leal -4*4(%esi), %esi
	jne 42f
	movl 3*4(%esi), %eax
	movl %eax, %edx
	shrl $26, %edx
	cmpl $3, %edx
	jne 42f
	andl $0x03FFFFFF, %eax
	shll $2, %eax
	movl %esi, %edx
	andl $0xF0000000, %edx
	orl %edx, %eax
	leal -KSEG0+0x100(%eax), %edx
	cmpl rdram_eff, %edx
	jae 42f
	pushl %esi
	movl %eax, %esi
	call inl_sinsp_at
	popl %esi
	jc 42f
	movl %esi, %eax
	movl $10*4, %edx
	call inl_range
	movl $27, inl_cyc
	movl $13, %eax
	jmp 9f
42:	movl $0, inl_ng
	movl %esi, %eax			# libultra sins (OoT's build)
	call inl_sins_at
	jc 5f
	movl $17, inl_cyc
	movl $6, %eax
	jmp 9f
5:	movl $inl_coss, %edi		# coss: its frame, then sins
	movl $6, %ecx
	xorl %edx, %edx
	call inl_words
	jne 8f
	addl $7*4, %esi
	addl $7*4, %edi
	movl $5, %ecx
	call inl_words
	leal -7*4(%esi), %esi
	jne 8f
	movl 6*4(%esi), %eax
	shrl $26, %eax
	cmpl $3, %eax
	jne 8f
	movl 6*4(%esi), %eax		# jal target
	andl $0x03FFFFFF, %eax
	shll $2, %eax
	movl %esi, %edx
	andl $0xF0000000, %edx
	orl %edx, %eax
	leal -KSEG0+0x100(%eax), %edx
	cmpl rdram_eff, %edx
	jae 8f
	pushl %esi
	movl %eax, %esi
	call inl_sins_at
	popl %esi
	jc 8f
	movl %esi, %eax
	movl $12*4, %edx
	call inl_range
	movl $29, inl_cyc
	movl $7, %eax
	jmp 9f
8:	xorl %eax, %eax
	movl $0, inl_ng
9:	popl %edi
	popl %esi
	ret

# inl_hook(eax=target) -> eax = 8 (osVirtualToPhysical: a snippet), 0x100 +
# kind of another native that can be called from the call site (a leaf
# returning to ra, no thread switch, no entry needed), or 0; inl_cyc, range
	.section .rodata
inl_hkinds:	.long (1 << 2) | (1 << 3) | (1 << 11) | (1 << 12) | (1 << 14) | (1 << 15) | (1 << 16) | (15 << 17) | (255 << 21)
	.text
inl_hook:
	.ifdef LLTEST
	pushl %eax
	call ll_selftest
	popl %eax
	.endif
	.ifdef NO_INL_HOOK
	xorl %eax, %eax
	ret
	.endif
	pushl unit_epc
	pushl hook_kind
	movl %eax, unit_epc
	movl $0, hook_kind
	movl $1, hle_sigonly
	call hle_match
	movl $0, hle_sigonly
	movl hook_kind, %eax
	popl hook_kind
	popl unit_epc
	testl %eax, %eax
	jz 9f
	cmpl $32, %eax
	jae 8f
	movl hle_cyc(,%eax,4), %ecx
	movl %ecx, inl_cyc
	pushl %eax
	movl hle_mw, %edx		# the dependency: the words matched
	shll $2, %edx
	movl br_tgt, %eax
	movl $0, inl_ng
	call inl_range
	popl %eax
	.ifdef INL_EDGE			# (verification: natives only at their
	cmpl $8, %eax			# entries, where they check the slice)
	jne 8f
	.endif
	cmpl $8, %eax
	.ifdef NO_INL_V2P
	je 8f
	.else
	je 9f
	.endif
	btl %eax, inl_hkinds
	jnc 8f
	orl $0x100, %eax
	ret
8:	xorl %eax, %eax
9:	ret

# try_inline -- at a branch (c_insn, br_tgt, esi = its pc): a jal to an
# inlined routine is compiled here, both exits included -> eax = 1; else 0
try_inline:
	movl c_insn, %eax
	shrl $26, %eax
	cmpl $3, %eax			# jal
	jne 8f
	leal 4(%esi), %eax		# slot done by a fused epilogue: no
	cmpl fuse_skip, %eax
	je 8f
	movl inl_nd, %eax		# room for its ranges
	cmpl $INLD-2, %eax
	ja 8f
	movl br_tgt, %eax
	call inl_match
	testl %eax, %eax
	jnz 10f
	movl br_tgt, %eax		# a routine with a native replacement?
	call inl_hook
	testl %eax, %eax
	jnz 10f
	.ifndef NO_INL_LEAF
	movl br_tgt, %eax		# a tiny leaf: its own instructions
	call inl_leaf
	testl %eax, %eax
	jns inl_leaf_emit
	.endif
	jmp 8f
10:	movl %eax, inl_kind
	movl inl_nd, %ecx		# the unit depends on them
	xorl %edx, %edx
7:	movl inl_ga(,%edx,4), %eax
	movl %eax, inl_dl(,%ecx,4)
	movl inl_gw(,%edx,4), %eax
	movl %eax, inl_dh(,%ecx,4)
	incl %ecx
	incl %edx
	cmpl inl_ng, %edx
	jb 7b
	movl %ecx, inl_nd
	.ifdef INLDEBUG
	DMSG "inline "
	DHEX inl_kind
	DMSG " at "
	DHEX %esi
	DMSG " -> "
	DHEX br_tgt
	DNL
	.endif
	call emit_tpl_insn		# the jal: link
	leal 1(%esi), %eax		# its delay slot (EPC = branch | 1)
	movl %eax, c_epc
	leal 4(%esi), %eax
	call decode_at
	movl c_op, %ecx
	cmpb $OK_NORMAL, 8(%ecx)
	jne 1f
	call emit_insn
	jmp 2f
1:	incl c_n			# (a branch there: a nop, as emit_block)
2:	call opt_flush
	.ifdef INL_EDGE			# (verification: the jal's edge kept, so
	movl br_tgt, %eax		# time slices end where they did)
	call opt_inl_edge
	movl $0, c_n
	.endif
	cmpl $1, inl_kind		# FPU work: CU1 checked
	jne 5f
	call opt_inl_cu1
5:	HPUSH				# both exits share the path so far
	pushl c_n
	movl inl_kind, %eax
	cmpl $0x100, %eax
	jb 11f
	andl $0xFF, %eax		# the native, called here (as hle_emit)
	movl hle_host(,%eax,4), %ecx
	addl %ecx, c_host
	addl %ecx, c_cat+12
	movl hle_fn(,%eax,4), %eax
	call opt_hle_call		# -> rel32 of "declined"
	movl %eax, inl_gp
	jmp 15f
11:	movl inl_par, %edx
	call opt_inl_body
15:	movl inl_cyc, %eax
	addl %eax, c_n
	leal 8(%esi), %eax		# (an interrupt to take: leave there)
	call opt_inl_exit
	cmpl $2, inl_kind		# results in GPRs: v0 (v1)
	jb 6f
	cmpl $11, inl_kind		# (__osRestoreInt: none)
	je 6f
	movl $2, %eax
	call opt_inl_def
	movl inl_kind, %eax		# IDO's 64-bit natives: v1, t6, t7 too
	subl $0x100+25, %eax
	cmpl $3, %eax
	ja 16f
	movl $3, %eax
	call opt_inl_def
	movl $14, %eax
	call opt_inl_def
	movl $15, %eax
	call opt_inl_def
16:	cmpl $6, inl_kind		# (v1: the 64-bit shifts)
	jae 6f
	cmpl $3, inl_kind
	jb 6f
	movl $3, %eax
	call opt_inl_def
6:	leal 8(%esi), %eax		# to the return point
	call emit_to
	popl c_n
	HPOP
	call opt_inl_slow		# CU1 clear: the ordinary call
	testl %eax, %eax
	jz 3f
	movl br_tgt, %eax
	call emit_to
3:	movl $1, %eax
	ret
8:	xorl %eax, %eax
	ret

# inl_leaf(eax=target) -> eax = n (the leaf's instructions before its jr
# ra), or -1: straight code the unit compiler handles in a block (no
# branch, jump, COP0 write...), up to INL_LEAFN instructions, then jr ra
# and its delay slot; nothing writes $fp or $ra, $sp only by addiu
# $sp, $sp, imm summing to 0 (a trivial frame).  Its range is the
# dependency (inl_range).
	.ifndef INL_LEAFN
	.set INL_LEAFN, 16
	.endif
inl_leaf:
	pushl %ebx
	pushl %esi
	pushl %edi
	movl %eax, %esi
	testl $3, %esi
	jnz 8f
	leal -KSEG0+4*INL_LEAFN+8(%esi), %eax
	cmpl rdram_eff, %eax
	ja 8f
	xorl %edi, %edi			# $sp delta
	xorl %ebx, %ebx			# i
1:	movl (%esi,%ebx,4), %eax
	cmpl $0x03E00008, %eax
	je 2f
	call inl_plain
	jc 8f
	incl %ebx
	cmpl $INL_LEAFN, %ebx
	jbe 1b
	jmp 8f
2:	movl 4(%esi,%ebx,4), %eax	# the delay slot
	call inl_plain
	jc 8f
	testl %edi, %edi
	jnz 8f
	movl $0, inl_ng
	movl %esi, %eax
	leal 8(,%ebx,4), %edx
	call inl_range
	movl %ebx, %eax
	jmp 9f
8:	movl $-1, %eax
9:	popl %edi
	popl %esi
	popl %ebx
	ret

# inl_plain(eax=insn, edi=$sp delta) -> CF set if not fit for a leaf
inl_plain:
	pushl %eax
	call rec_decode
	shll $4, %eax
	movzbl op_tab+8(%eax), %ecx
	popl %eax
	cmpl $OK_NORMAL, %ecx
	jne 9f
	movl %eax, %ecx
	shrl $16, %ecx
	cmpl $0x27BD, %ecx		# addiu $sp, $sp, imm
	jne 1f
	movswl %ax, %eax
	addl %eax, %edi
	clc
	ret
1:	call insn_ud			# writes $sp $fp $ra: no
	testl $7 << 29, %edx
	jnz 9f
	clc
	ret
9:	stc
	ret

# inl_leaf_emit (from try_inline: eax = n, esi = the jal) -- link, delay
# slot, the leaf's instructions with the register cache kept (EPC each
# its own address, so a fault inside is the leaf's), jr ra counted, its
# slot, the edge to the return point
inl_leaf_emit:
	pushl %eax
	movl 4(%esi), %eax		# the jal's slot setting $ra: no
	call insn_dest
	cmpl $31, %eax
	popl %eax
	jne 5f
	xorl %eax, %eax
	ret
5:	pushl %ebx
	pushl %edi
	movl %eax, %edi			# n
	movl inl_nd, %ecx		# the unit depends on the leaf's words
	movl inl_ga, %eax
	movl %eax, inl_dl(,%ecx,4)
	movl inl_gw, %eax
	movl %eax, inl_dh(,%ecx,4)
	incl inl_nd
	.ifdef INLDEBUG
	DMSG "inline leaf "
	DHEX %edi
	DMSG " at "
	DHEX %esi
	DMSG " -> "
	DHEX br_tgt
	DNL
	.endif
	call emit_tpl_insn		# the jal: link
	leal 1(%esi), %eax
	movl %eax, c_epc
	leal 4(%esi), %eax
	call decode_at
	movl c_op, %ecx
	cmpb $OK_NORMAL, 8(%ecx)
	jne 1f
	call emit_insn
	jmp 2f
1:	incl c_n
2:
	.ifdef INL_EDGE
	call opt_flush
	movl br_tgt, %eax
	call opt_inl_edge
	movl $0, c_n
	.endif
	movl br_tgt, %ebx		# the leaf
3:	testl %edi, %edi
	jz 4f
	movl %ebx, c_epc
	movl %ebx, %eax
	call decode_at
	call emit_insn
	addl $4, %ebx
	decl %edi
	jmp 3b
4:	incl c_n			# jr ra
	leal 1(%ebx), %eax
	movl %eax, c_epc
	leal 4(%ebx), %eax
	call decode_at
	call emit_insn
	popl %edi
	popl %ebx
	leal 8(%esi), %eax		# to the return point
	call emit_to
	movl $1, %eax
	ret

# ------------------------------------------------------------------ liveness

# bwalk(eax=leader index) -- the block's instructions as emit_block will
# take them: per instruction GPR use/def (bw_use/bw_def), successors
# bw_s1/bw_s2 (leader index, -1 leaves the unit, -2 none).  A likely
# branch's delay slot counts as using, never as defining (it may not run).
bwalk:
	pushl %ebx
	pushl %esi
	pushl %edi
	movl %eax, %edi
	movl lead(,%edi,4), %esi
	xorl %ebx, %ebx
	movl $-2, bw_s1
	movl $-2, bw_s2
1:	cmpl lead(,%edi,4), %esi
	je 2f
	movl %esi, %eax			# falls into the next leader
	call lead_find
	testl %eax, %eax
	js 2f
	movl %eax, bw_s1
	jmp 9f
2:	IN_RAM %esi
	jae 8f
	cmpl $BWMAX-2, %ebx
	jae 8f
	movl (%esi), %eax
	call bw_add
	movl (%esi), %eax
	call rec_decode
	shll $4, %eax
	movzbl op_tab+8(%eax), %ecx
	cmpl $OK_NORMAL, %ecx
	jne 3f
	addl $4, %esi
	jmp 1b
3:	cmpl $OK_END, %ecx
	jae 8f
	movl %ecx, bw_kind
	leal 4(%esi), %ecx		# delay slot
	IN_RAM %ecx
	jae 8f
	movl 4(%esi), %eax
	call rec_decode
	shll $4, %eax
	cmpb $OK_NORMAL, op_tab+8(%eax)
	jne 4f
	movl 4(%esi), %eax
	call bw_add
	cmpl $OK_BRL, bw_kind
	jne 5f
	movl $0, bw_def-4(,%ebx,4)	# likely: the slot may be skipped
	jmp 5f
4:	movl $0, bw_use(,%ebx,4)	# branch in a delay slot: a nop
	movl $0, bw_def(,%ebx,4)
	movl $0, bw_word(,%ebx,4)
	incl %ebx
5:	movl (%esi), %edx		# successors
	cmpl $OK_JR, bw_kind
	je 8f
	cmpl $OK_J, bw_kind
	jne 6f
	movl %edx, %eax			# j: in the unit; jal: leaves
	shrl $26, %eax
	cmpl $2, %eax
	jne 8f
	andl $0x03FFFFFF, %edx
	shll $2, %edx
	leal 4(%esi), %eax
	andl $0xF0000000, %eax
	orl %edx, %eax
	call lead_find
	movl %eax, bw_s1		# (-1 if outside)
	jmp 9f
6:	movswl %dx, %eax		# conditional: target and fall-through
	leal 4(%esi,%eax,4), %eax
	call lead_find
	movl %eax, bw_s1
	leal 8(%esi), %eax
	call lead_find
	movl %eax, bw_s2
	jmp 9f
8:	movl $-1, bw_s1			# leaves the unit
9:	movl %ebx, bw_n
	popl %edi
	popl %esi
	popl %ebx
	ret

# bw_add(eax=insn) -- append its use/def to the walk (ebx = count)
bw_add:
	movl %eax, bw_word(,%ebx,4)
	call insn_ud
	movl %eax, bw_use(,%ebx,4)
	movl %edx, bw_def(,%ebx,4)
	incl %ebx
	ret

# succ_in(eax=successor) -> eax = what it needs live
succ_in:
	testl %eax, %eax
	js 1f
	movl blk_in(,%eax,4), %eax
	ret
1:	cmpl $-1, %eax
	movl $-2, %eax			# leaving the unit: everything
	je 2f
	xorl %eax, %eax
2:	ret

# unit_liveness -- gen/kill and successors per block, then the usual
# backward fixed point (blocks in reverse address order)
unit_liveness:
	pushl %ebx
	pushl %esi
	pushl %edi
	movl $0, ut_n
	xorl %edi, %edi
1:	cmpl nlead, %edi
	jae 4f
	movl %edi, %eax			# decode the block once into ut_*
	call bwalk
	movl ut_n, %esi
	movl %esi, blk_first(,%edi,4)
	movl bw_n, %eax
	leal (%esi,%eax), %edx
	cmpl $UTMAX, %edx
	jbe 13f
	xorl %eax, %eax			# (table full: treated as empty, exits all-live)
	movl $-1, bw_s1
	movl $-2, bw_s2
13:	movl %eax, blk_n(,%edi,4)
	addl %eax, ut_n
	xorl %edx, %edx			# likely branch at the end?
	cmpl $OK_BRL, bw_kind
	jne 14f
	cmpl $-2, bw_s2
	je 14f
	incl %edx
14:	movl %edx, blk_brl(,%edi,4)
	xorl %ecx, %ecx			# gen
	xorl %edx, %edx			# kill
	xorl %ebx, %ebx
2:	cmpl blk_n(,%edi,4), %ebx
	jae 3f
	pushl bw_word(,%ebx,4)
	popl ut_word(,%esi,4)
	movl bw_def(,%ebx,4), %eax
	movl %eax, ut_def(,%esi,4)
	movl bw_use(,%ebx,4), %eax
	movl %eax, ut_use(,%esi,4)
	incl %esi
	notl %edx
	andl %edx, %eax
	notl %edx
	orl %eax, %ecx
	orl bw_def(,%ebx,4), %edx
	incl %ebx
	jmp 2b
3:	movl %ecx, blk_gen(,%edi,4)
	movl %edx, blk_kill(,%edi,4)
	movl %ecx, blk_in(,%edi,4)
	movl bw_s1, %eax
	movl %eax, blk_s1(,%edi,4)
	movl bw_s2, %eax
	movl %eax, blk_s2(,%edi,4)
	incl %edi
	jmp 1b
4:	xorl %esi, %esi			# changed
	movl nlead, %edi
5:	decl %edi
	js 6f
	movl blk_s1(,%edi,4), %eax
	call succ_in
	movl %eax, %ebx
	movl blk_s2(,%edi,4), %eax
	call succ_in
	orl %eax, %ebx
	movl %ebx, blk_out(,%edi,4)
	movl blk_kill(,%edi,4), %eax
	notl %eax
	andl %ebx, %eax
	orl blk_gen(,%edi,4), %eax
	cmpl blk_in(,%edi,4), %eax
	je 5b
	movl %eax, blk_in(,%edi,4)
	movl $1, %esi
	jmp 5b
6:	testl %esi, %esi
	jnz 4b
	popl %edi
	popl %esi
	popl %ebx
	ret

# unit_fliveness -- the same for FPRs, from the decoded table (a likely
# branch's delay slot defines nothing: it may not run)
unit_fliveness:
	pushl %ebx
	pushl %esi
	pushl %edi
	xorl %edi, %edi
1:	cmpl nlead, %edi
	jae 4f
	movl blk_first(,%edi,4), %esi
	movl blk_n(,%edi,4), %ebx
	addl %esi, %ebx
	movl %ebx, uf_end
	movl $0, uf_gen
	movl $0, uf_kill
2:	cmpl uf_end, %esi
	jae 3f
	movl ut_word(,%esi,4), %eax
	call insn_fud
	movl uf_kill, %ecx
	notl %ecx
	andl %ecx, %eax
	orl %eax, uf_gen
	leal 1(%esi), %ecx		# the slot of a likely branch: no kill
	cmpl uf_end, %ecx
	jne 5f
	cmpl $0, blk_brl(,%edi,4)
	jne 6f
5:	orl %edx, uf_kill
6:	incl %esi
	jmp 2b
3:	movl uf_gen, %eax
	movl %eax, blk_fgen(,%edi,4)
	movl %eax, blk_fin(,%edi,4)
	movl uf_kill, %eax
	movl %eax, blk_fkill(,%edi,4)
	incl %edi
	jmp 1b
4:	xorl %esi, %esi			# backward fixed point
	movl nlead, %edi
7:	decl %edi
	js 8f
	movl blk_s1(,%edi,4), %eax
	call succ_fin
	movl %eax, %ebx
	movl blk_s2(,%edi,4), %eax
	call succ_fin
	orl %eax, %ebx
	movl %ebx, blk_fout(,%edi,4)
	movl blk_fkill(,%edi,4), %eax
	notl %eax
	andl %ebx, %eax
	orl blk_fgen(,%edi,4), %eax
	cmpl blk_fin(,%edi,4), %eax
	je 7b
	movl %eax, blk_fin(,%edi,4)
	movl $1, %esi
	jmp 7b
8:	testl %esi, %esi
	jnz 4b
	popl %edi
	popl %esi
	popl %ebx
	ret
succ_fin:
	testl %eax, %eax
	js 1f
	movl blk_fin(,%eax,4), %eax
	ret
1:	cmpl $-1, %eax
	movl $-1, %eax			# leaving the unit: every FPR
	je 2f
	xorl %eax, %eax
2:	ret

# block_fla(eax=leader index) -- FPRs live after each instruction
block_fla:
	pushl %ebx
	pushl %esi
	pushl %edi
	pushl %ebp
	movl %eax, %edi
	movl blk_fout(,%edi,4), %eax
	movl %eax, o_fliveout
	movl blk_first(,%edi,4), %esi
	movl blk_n(,%edi,4), %ebx
1:	decl %ebx
	js 3f
	movl %eax, fla_tab(,%ebx,4)
	pushl %eax
	leal (%esi,%ebx), %ecx
	movl ut_word(,%ecx,4), %eax
	call insn_fud
	movl %eax, %ecx			# read
	popl %eax
	leal 1(%ebx), %ebp		# (a likely branch's slot kills nothing)
	cmpl blk_n(,%edi,4), %ebp
	jne 2f
	cmpl $0, blk_brl(,%edi,4)
	jne 4f
2:	notl %edx
	andl %edx, %eax
4:	orl %ecx, %eax
	jmp 1b
3:	popl %ebp
	popl %edi
	popl %esi
	popl %ebx
	ret

# unit_weights -- loop depth per block (a back edge s -> t, t <= s, nests
# blocks t..s), then per register: uses and definitions weighted 4^depth
# (into ucnt, which picks the homes)
unit_weights:
	pushl %ebx
	pushl %esi
	pushl %edi
	xorl %edi, %edi
1:	cmpl nlead, %edi
	jae 2f
	movl $0, blk_depth(,%edi,4)
	incl %edi
	jmp 1b
2:	xorl %edi, %edi			# back edges
3:	cmpl nlead, %edi
	jae 6f
	movl blk_s1(,%edi,4), %eax
	call nest
	movl blk_s2(,%edi,4), %eax
	call nest
	incl %edi
	jmp 3b
6:	xorl %ecx, %ecx
7:	movl $0, ucnt(,%ecx,4)
	incl %ecx
	cmpl $32, %ecx
	jb 7b
	xorl %edi, %edi			# weighted counts
8:	cmpl nlead, %edi
	jae 12f
	movl blk_depth(,%edi,4), %ecx
	cmpl $4, %ecx
	jbe 9f
	movl $4, %ecx
9:	addl %ecx, %ecx
	movl $1, %esi
	shll %cl, %esi			# weight
	movl blk_first(,%edi,4), %ebx
	movl blk_n(,%edi,4), %eax
	addl %ebx, %eax
	movl %eax, uw_end
10:	cmpl uw_end, %ebx
	jae 11f
	movl ut_use(,%ebx,4), %edx
	orl ut_def(,%ebx,4), %edx
	andl $-2, %edx
13:	bsfl %edx, %ecx
	jz 14f
	btrl %ecx, %edx
	addl %esi, ucnt(,%ecx,4)
	jmp 13b
14:	incl %ebx
	jmp 10b
11:	incl %edi
	jmp 8b
12:	popl %edi
	popl %esi
	popl %ebx
	ret
# nest(eax=successor of block edi) -- a back edge nests blocks eax..edi
nest:
	testl %eax, %eax
	js 2f
	cmpl %edi, %eax
	ja 2f
1:	incl blk_depth(,%eax,4)
	incl %eax
	cmpl %edi, %eax
	jbe 1b
2:	ret

# block_la(eax=leader index) -- live-after set of each instruction
block_la:
	pushl %ebx
	pushl %esi
	pushl %edi
	movl %eax, %esi
	movl lead(,%esi,4), %eax
	movl %eax, la_base
	movl blk_first(,%esi,4), %edi
	shll $2, %edi			# (byte offset into ut_*)
	movl blk_out(,%esi,4), %eax
	movl %eax, o_liveout
	movl blk_n(,%esi,4), %ebx
	movl %ebx, la_n
1:	decl %ebx
	js 2f
	movl %eax, la_tab(,%ebx,4)
	movl ut_def(%edi,%ebx,4), %edx
	notl %edx
	andl %edx, %eax
	orl ut_use(%edi,%ebx,4), %eax
	jmp 1b
2:	popl %edi
	popl %esi
	popl %ebx
	ret

# ------------------------------------------------------------------ fused branches

# try_fbranch(esi=branch pc, br_kind/br_tgt set, cache flushed) -> eax = 1
# if the branch, its delay slot and both edges were emitted (opt.s): plain
# compare branches (and likely forms) and j, with every target in the unit.
# The condition is tested by one cmp/jcc on the cached operands instead of
# bflag, and the block is charged once.
try_fbranch:
	pushl %ebx
	pushl %edi
	.ifndef NO_JRIC
	cmpl $OK_JR, br_kind		# jr rs: inline-cached register jump
	jne 1f
	movl c_insn, %eax
	andl $0xFC1FFFFF, %eax
	cmpl $0x00000008, %eax
	je .Lfb_jr
1:
	.endif
	leal 4(%esi), %eax		# delay slot taken by a fused epilogue
	cmpl fuse_skip, %eax
	je .Lfb_no
	movl br_tgt, %eax		# taken target inside the unit
	call lead_find
	testl %eax, %eax
	js .Lfb_no
	movl %eax, %ebx
	cmpl $OK_J, br_kind
	je .Lfb_j
	movl c_insn, %eax
	call br_kind_of
	testl %eax, %eax
	jz .Lfb_no
	movl %eax, br_cc
	cmpl $32, br_a			# bc1: not if the delay slot sets the
	jne 15f				# condition (c.cond / ctc1); CU1 check now
	movl 4(%esi), %eax
	call writes_fcc
	jnc .Lfb_no
	call cu1_check
15:
	leal 8(%esi), %eax		# not-taken target inside the unit
	call lead_find
	testl %eax, %eax
	js .Lfb_no
	movl %eax, %edi
	cmpl $0, br_a			# both $zero: decided now
	jne 1f
	cmpl $0, br_b
	jne 1f
	movl br_cc, %eax		# je jge jle: taken; jne jl jg: never
	cmpl $4, %eax
	je .Lfb_always
	cmpl $0xD, %eax
	je .Lfb_always
	cmpl $0xE, %eax
	je .Lfb_always
	cmpl $OK_BRL, br_kind
	je .Lfb_never_l
	jmp .Lfb_never
1:	cmpl $OK_BRL, br_kind
	je .Lfb_likely
	movl 4(%esi), %eax		# delay slot must leave the operands alone
	call insn_dest
	testl %eax, %eax
	jz 2f
	cmpl br_a, %eax
	je .Lfb_no
	cmpl br_b, %eax
	je .Lfb_no
2:	incl c_n			# the branch
	call fb_delay
	movl o_liveout, %eax
	call br_uses
	movl %eax, o_fmask
	movl o_fliveout, %eax
	movl %eax, o_ffmask
	call opt_flush_local
	movl $-2, o_fmask
	movl $-1, o_ffmask
	movl %ebx, %eax
	movl %edi, %edx
	movl br_tgt, %ecx
	pushl %ebx
	leal 8(%esi), %ebx
	call opt_brcode
	popl %ebx
	jmp .Lfb_yes
.Lfb_likely:
	incl c_n
	movl %esi, %eax			# live after the branch (before its slot)
	call live_at
	call br_uses			# and what the compare itself reads
	movl %eax, o_fmask
	movl %esi, %eax
	call flive_at
	movl %eax, o_ffmask
	call opt_flush_local		# both paths start from this state
	movl $-2, o_fmask
	movl $-1, o_ffmask
	call opt_brl_test		# not taken: skip the delay slot
	pushl %eax
	HPUSH
	call fb_delay
	movl %ebx, %eax
	movl br_tgt, %edx
	call opt_goto
	HPOP
	popl %eax
	call patch_here
	movl %edi, %eax
	leal 8(%esi), %edx
	call opt_goto
	jmp .Lfb_yes
.Lfb_never_l:				# bnel $0,$0: delay slot never runs
	addl $2, c_n
	jmp 3f
.Lfb_never:
	incl c_n
	call fb_delay
3:	movl %edi, %eax
	leal 8(%esi), %edx
	call opt_goto
	jmp .Lfb_yes
.Lfb_j:
	movl c_insn, %eax		# j only (jal leaves the unit)
	shrl $26, %eax
	cmpl $2, %eax
	jne .Lfb_no
.Lfb_always:
	incl c_n
	call fb_delay
	movl %ebx, %eax
	movl br_tgt, %edx
	call opt_goto
	jmp .Lfb_yes
.Lfb_jr:
	movl c_insn, %ebx		# ebx = rs
	shrl $21, %ebx
	andl $31, %ebx
	incl c_n			# the jr
	xorl %edi, %edi			# edi: target saved in btarget first
	leal 4(%esi), %eax
	cmpl fuse_skip, %eax		# slot done by a fused epilogue
	jne 1f
	movl $0, fuse_skip
	incl c_n
	jmp 3f
1:	movl 4(%esi), %eax		# the slot overwrites rs: save it first
	call insn_dest
	cmpl %ebx, %eax
	jne 2f
	movl %ebx, %eax
	call opt_save_btarget
	movl $1, %edi
2:	call fb_delay
3:	call opt_flush			# leaving the unit
	movl %ebx, %eax
	movl %edi, %edx
	call opt_jr
	jmp .Lfb_yes
.Lfb_yes:
	movl $1, %eax
	popl %edi
	popl %ebx
	ret
.Lfb_no:
	xorl %eax, %eax
	popl %edi
	popl %ebx
	ret

# br_uses(eax=mask) -> eax = mask + the compare's operands (br_a, br_b)
br_uses:
	movl br_a, %ecx
	btsl %ecx, %eax
	movl br_b, %ecx
	btsl %ecx, %eax
	ret

# writes_fcc(eax=insn) -> CF set if it cannot change FCR31 (not c.cond,
# ctc1, or anything else in COP1 beyond the arithmetic and moves)
writes_fcc:
	movl %eax, %ecx
	shrl $26, %ecx
	cmpl $0x11, %ecx
	jne 8f
	movl %eax, %ecx
	shrl $21, %ecx
	andl $31, %ecx
	cmpl $6, %ecx			# ctc1
	je 9f
	cmpl $16, %ecx
	jb 8f
	andl $63, %eax			# c.cond
	cmpl $0x30, %eax
	jae 9f
8:	stc
	ret
9:	clc
	ret

# fb_delay -- the delay slot of the branch at esi
fb_delay:
	leal 1(%esi), %eax		# EPC = branch | 1
	movl %eax, c_epc
	leal 4(%esi), %eax
	call decode_at
	movl c_op, %ecx
	cmpb $OK_NORMAL, 8(%ecx)
	jne 1f
	jmp emit_insn
1:	incl c_n			# branch in a delay slot: a nop
	ret

# ------------------------------------------------------------------ fusion
# try_fuse(esi=pc, not a delay slot) -> eax = instructions consumed (0: none)
# Multi-instruction patterns of compiled MIPS code, emitted as x86 that maps
# onto them directly.  A fused group never crosses a block leader.

	.bss
fz_n:		.space 4		# entries in the run
fz_off:		.space 64*4		# $sp offsets
fz_reg:		.space 64*4		# registers
fz_N:		.space 4		# frame size
fz_pos:		.space 64*4		# instruction index of each save/load
fz_ilv:		.space 64*4		# instruction index of interleaved insns
fz_nilv:	.space 4
fz_end:		.space 4		# instructions in the group
	.globl fuse_skip
fuse_skip:	.space 4		# delay slot already emitted by a fused epilogue
	.ifdef DEBUG
	.globl fz_st_pro, fz_st_push, fz_st_epi, fz_st_pop, fz_st_li, fz_st_abs
fz_st_pro:	.space 4		# fused prologues / their pushes
fz_st_push:	.space 4
fz_st_epi:	.space 4		# fused epilogues / their pops
fz_st_pop:	.space 4
fz_st_li:	.space 4		# lui+addiu/ori
fz_st_abs:	.space 4		# lui+absolute load/store
	.endif
	.text

	.macro INSN_AT reg, k		# instruction word at esi + 4k
	movl 4*\k(%esi), \reg
	.endm

# not_leader(eax=vaddr) -> ZF set if eax is not a leader of this unit
not_leader:
	pushl %ecx
	pushl %edx
	call lead_find
	cmpl $-1, %eax
	popl %edx
	popl %ecx
	ret

	.globl try_fuse
try_fuse:
	IN_RAM %esi
	jae .Lnofuse
	pushl %ebx
	pushl %edi
	pushl %ebp
	INSN_AT %eax, 0
	movl %eax, %edx
	shrl $16, %edx
	cmpl $0x27BD, %edx		# addiu $sp, $sp, imm
	je .Lsp_adjust
	movl %eax, %edx
	andl $0xFC000000, %edx
	cmpl $0x3C000000, %edx		# lui: constant tracking (opt.s) does it
	je .Lfz_none
	shrl $16, %eax			# lw rt, off($sp): epilogue?
	andl $0xFFE0, %eax
	cmpl $0x8FA0, %eax
	je .Lepilogue
.Lfz_none:
	xorl %eax, %eax
.Lfz_out:
	popl %ebp
	popl %edi
	popl %ebx
	ret
.Lnofuse:
	xorl %eax, %eax
	ret

# ---- prologue: addiu $sp,$sp,-N, then saves `sw rX, off($sp)` (contiguous
# slots) possibly interleaved with register-only instructions.  Emitted as
# the pushes, then the interleaved instructions in order.  A save is taken
# only while no earlier interleaved instruction wrote its register.
.Lsp_adjust:
	movswl %ax, %ecx
	testl %ecx, %ecx
	jns .Lfz_none			# growing only
	negl %ecx
	movl %ecx, fz_N
	movl $0, fz_n
	movl $0, fz_nilv
	xorl %ebp, %ebp			# registers written by interleaved insns
	movl $1, %ebx			# instruction index
1:	cmpl $64, fz_n
	jae 2f
	cmpl $64, fz_nilv
	jae 2f
	leal (%esi,%ebx,4), %eax
	call not_leader
	jne 2f
	movl (%esi,%ebx,4), %eax
	movl %eax, %edx
	shrl $16, %edx
	andl $0xFFE0, %edx
	cmpl $0xAFA0, %edx		# sw rt, off($sp)
	jne 3f
	movl %eax, %edx
	shrl $16, %edx
	andl $31, %edx			# rt
	cmpl $29, %edx
	je 2f
	btl %edx, %ebp			# overwritten before its save: stop
	jc 2f
	movswl %ax, %eax		# off
	testl $3, %eax
	jnz 2f
	testl %eax, %eax
	js 2f
	cmpl fz_N, %eax
	jge 2f
	movl fz_n, %ecx
	movl %eax, fz_off(,%ecx,4)
	movl %edx, fz_reg(,%ecx,4)
	movl %ebx, fz_pos(,%ecx,4)
	incl fz_n
	incl %ebx
	jmp 1b
3:	call fz_regop			# eax = insn -> CF clear: ok, edx = dest
	jc 2f
	cmpl $29, %edx			# must not write $sp
	je 2f
	btsl %edx, %ebp
	movl fz_nilv, %ecx
	movl %ebx, fz_ilv(,%ecx,4)
	incl fz_nilv
	incl %ebx
	jmp 1b
2:	call fz_contiguous		# longest prefix of saves with contiguous offsets
	testl %eax, %eax
	jz .Lfz_none
	movl %eax, fz_n
	movl fz_pos-4(,%eax,4), %ebx	# the group ends after the last save taken
	incl %ebx
	movl %ebx, fz_end
	call fz_sort_desc
	call opt_flush			# pushes read gpr[]
	movl fz_N, %eax			# subl N - (top + 4)
	subl fz_off, %eax
	subl $4, %eax
	jz 3f
	movl %eax, fv+K_ARG0*4
	movl $tpl_F_SUBSP, %eax
	call emit_tpl
3:	xorl %ebx, %ebx			# pushes, highest slot first
4:	cmpl fz_n, %ebx
	jae 5f
	movl fz_reg(,%ebx,4), %eax
	call emit_push
	incl %ebx
	jmp 4b
5:	movl fz_n, %eax			# subl lowest slot offset
	movl fz_off-4(,%eax,4), %eax
	testl %eax, %eax
	jz 6f
	movl %eax, fv+K_ARG0*4
	movl $tpl_F_SUBSP, %eax
	call emit_tpl
6:	movl fz_n, %eax
	.ifdef DEBUG
	incl fz_st_pro
	addl %eax, fz_st_push
	.endif
	incl %eax			# + the addiu
	addl %eax, c_n
	call fz_emit_ilv		# interleaved instructions inside the group
	movl fz_end, %eax
	jmp .Lfz_out

# ---- epilogue: loads `lw rX, off($sp)` (contiguous slots) possibly
# interleaved with register-only instructions that neither read nor write
# a register loaded later in the group, nor touch $sp; then optionally
# addiu $sp,$sp,N (directly, or in the delay slot of jr $ra).  Emitted as
# the pops, the $sp adjustment, then the interleaved instructions.
.Lepilogue:
	movl $0, fz_n
	movl $0, fz_nilv
	xorl %ebx, %ebx
1:	cmpl $64, fz_n
	jae 2f
	cmpl $64, fz_nilv
	jae 2f
	testl %ebx, %ebx
	jz 7f
	leal (%esi,%ebx,4), %eax
	call not_leader
	jne 2f
7:	movl (%esi,%ebx,4), %eax
	movl %eax, %edx
	shrl $16, %edx
	andl $0xFFE0, %edx
	cmpl $0x8FA0, %edx		# lw rt, off($sp)
	jne 10f
	movl %eax, %edx
	shrl $16, %edx
	andl $31, %edx
	testl %edx, %edx
	jz 2f
	cmpl $29, %edx
	je 2f
	xorl %ecx, %ecx			# registers must be distinct
8:	cmpl fz_n, %ecx
	jae 9f
	cmpl fz_reg(,%ecx,4), %edx
	je 2f
	incl %ecx
	jmp 8b
9:	movswl %ax, %eax
	testl $3, %eax
	jnz 2f
	testl %eax, %eax
	js 2f
	movl fz_n, %ecx
	movl %eax, fz_off(,%ecx,4)
	movl %edx, fz_reg(,%ecx,4)
	movl %ebx, fz_pos(,%ecx,4)
	incl fz_n
	incl %ebx
	jmp 1b
10:	cmpl $0, fz_n			# interleaved: only after the first load
	je 2f
	call fz_regop
	jc 2f
	movl fz_nilv, %ecx
	movl %ebx, fz_ilv(,%ecx,4)
	incl fz_nilv
	incl %ebx
	jmp 1b
2:	call fz_epi_cut			# drop loads that an interleaved insn depends on
	cmpl $0, fz_n
	je .Lfz_none
	movl fz_n, %eax			# the whole (cut) run must be contiguous
	pushl %eax
	call fz_contiguous
	popl %ecx
	cmpl %ecx, %eax
	jne .Lfz_none
	movl fz_pos-4(,%eax,4), %ebx	# group ends after the last load
	incl %ebx
	movl %ebx, fz_end
	xorl %ebp, %ebp			# ebp: 0 no addiu, 1 addiu, 2 jr $ra + addiu
	movl $0, fz_N
	leal (%esi,%ebx,4), %eax	# what follows the group?
	call not_leader
	jne 3f
	movl (%esi,%ebx,4), %eax
	movl $1, %ebp
	cmpl $0x03E00008, %eax		# jr $ra
	jne 11f
	movl 4(%esi,%ebx,4), %eax
	movl $2, %ebp
11:	movl %eax, %edx
	shrl $16, %edx
	cmpl $0x27BD, %edx		# addiu $sp, $sp, N
	jne 12f
	movswl %ax, %eax
	testl %eax, %eax
	jle 12f
	movl %eax, fz_N
	jmp 3f
12:	xorl %ebp, %ebp
3:	call fz_sort_desc		# pop lowest slot first: walk from the end
	call opt_flush			# pops write gpr[]
	movl fz_n, %eax
	movl fz_off-4(,%eax,4), %ecx	# lowest
	movl fz_off, %edx		# highest
	addl $4, %edx
	testl %ebp, %ebp
	jz 13f
	cmpl fz_N, %edx
	jbe 13f
	xorl %ebp, %ebp			# slots beyond the frame: keep the addiu
13:	testl %ecx, %ecx
	jz 4f
	movl %ecx, fv+K_ARG0*4
	movl $tpl_F_ADDSP, %eax
	call emit_tpl
4:	movl fz_n, %ebx
5:	decl %ebx
	js 6f
	movl fz_reg(,%ebx,4), %eax
	call emit_pop
	jmp 5b
6:	movl fz_off, %eax		# %esp = sp + top + 4 now
	addl $4, %eax
	testl %ebp, %ebp
	jnz 14f
	movl %eax, fv+K_ARG0*4		# no addiu: back to sp
	movl $tpl_F_SUBSP, %eax
	call emit_tpl
	jmp 7f
14:	movl fz_N, %ecx			# addiu absorbed: on to sp + N
	subl %eax, %ecx
	jz 7f
	movl %ecx, fv+K_ARG0*4
	movl $tpl_F_ADDSP, %eax
	call emit_tpl
7:	call opt_reload_homes		# pops wrote gpr[]
	movl fz_n, %eax
	.ifdef DEBUG
	incl fz_st_epi
	addl %eax, fz_st_pop
	.endif
	addl %eax, c_n
	call fz_emit_ilv
	movl fz_end, %eax
	cmpl $1, %ebp
	jne 8f
	incl c_n			# + the addiu right after the group
	incl %eax
	jmp .Lfz_out
8:	cmpl $2, %ebp
	jne .Lfz_out
	leal 4(%esi,%eax,4), %edx	# jr follows; its delay slot is done
	movl %edx, fuse_skip
	jmp .Lfz_out

# fz_regop(eax=insn) -> CF clear if a register-only instruction that cannot
# trap (ALU, shifts, moves, lui, mult/div, mfhi/mflo); edx = its destination
fz_regop:
	movl %eax, %ecx
	shrl $26, %ecx
	testl %ecx, %ecx
	jz 1f
	cmpl $0x08, %ecx		# addi .. lui
	jb 9f
	cmpl $0x0F, %ecx
	jbe 2f
	cmpl $0x18, %ecx		# daddi, daddiu
	je 2f
	cmpl $0x19, %ecx
	je 2f
	jmp 9f
1:	movl %eax, %ecx			# SPECIAL by funct
	andl $63, %ecx
	cmpl $0x08, %ecx		# jr, jalr, syscall, break, sync
	jb 3f
	cmpl $0x10, %ecx
	jb 9f
	cmpl $0x30, %ecx		# traps
	jb 3f
	cmpl $0x38, %ecx
	jb 9f
3:	movl %eax, %edx			# R-type: rd
	shrl $11, %edx
	andl $31, %edx
	clc
	ret
2:	movl %eax, %edx			# I-type: rt
	shrl $16, %edx
	andl $31, %edx
	clc
	ret
9:	stc
	ret

# fz_epi_cut -- keep only the loads before the first interleaved instruction
# that reads/writes a register loaded later or touches $sp
fz_epi_cut:
	pushl %ebx
	pushl %esi
	pushl %edi
	xorl %edi, %edi			# interleaved index
1:	cmpl fz_nilv, %edi
	jae 9f
	movl fz_ilv(,%edi,4), %ecx	# its instruction index
	movl 4(%esp), %esi		# (esi of try_fuse)
	movl (%esi,%ecx,4), %eax
	pushl %ecx
	call fz_regop
	popl %ecx
	movl (%esi,%ecx,4), %eax
	movl %eax, %ebx			# registers it names: rs, rt, dest
	shrl $21, %ebx
	andl $31, %ebx
	shrl $16, %eax
	andl $31, %eax
	cmpl $29, %ebx			# $sp involved: cut here
	je 5f
	cmpl $29, %eax
	je 5f
	cmpl $29, %edx
	je 5f
	xorl %esi, %esi			# loads after this instruction
2:	cmpl fz_n, %esi
	jae 4f
	cmpl %ecx, fz_pos(,%esi,4)
	jb 3f
	movl fz_reg(,%esi,4), %ebp
	cmpl %ebp, %ebx
	je 5f
	cmpl %ebp, %eax
	je 5f
	cmpl %ebp, %edx
	je 5f
3:	incl %esi
	jmp 2b
4:	incl %edi
	jmp 1b
5:	xorl %esi, %esi			# keep loads before instruction index ecx
6:	cmpl fz_n, %esi
	jae 7f
	cmpl %ecx, fz_pos(,%esi,4)
	ja 7f
	incl %esi
	jmp 6b
7:	movl %esi, fz_n
	movl %edi, fz_nilv		# and the interleaved ones before it
9:	popl %edi
	popl %esi
	popl %ebx
	ret

# fz_emit_ilv -- emit the interleaved instructions inside the group
# (index < fz_end) in program order, after the pushes/pops
fz_emit_ilv:
	pushl %ebx
	pushl %edi
	xorl %ebx, %ebx
1:	cmpl fz_nilv, %ebx
	jae 9f
	movl fz_ilv(,%ebx,4), %edi
	cmpl fz_end, %edi
	jae 9f
	leal (%esi,%edi,4), %eax
	movl %eax, c_epc
	call decode_at
	call emit_insn
	incl %ebx
	jmp 1b
9:	popl %edi
	popl %ebx
	ret

# emit_insn -- the current instruction through the register cache, or
# (cache written back) its template
	.globl emit_insn
emit_insn:
	call opt_dead			# result never read: nothing to do
	jc 1f
	call opt_insn
	testl %eax, %eax
	jnz 1f
	jmp emit_tpl_insn
1:	incl c_n
	ret

# emit_tpl_insn -- the current instruction's template, cache written back
# before and a home it writes reloaded after
emit_tpl_insn:
	.ifndef TPL_FULL
	movl c_op, %eax			# no helper call: only what it touches
	testb $1, 12(%eax)
	jnz 1f
	cmpb $OK_NORMAL, 8(%eax)	# branches: the old path needs gpr[] whole
	jne 1f
	.ifdef TPL_FPONLY		# debugging: COP1 arithmetic only
	movl c_insn, %eax
	shrl $26, %eax
	cmpl $0x11, %eax
	jne 1f
	movl c_insn, %eax
	testl $0x02000000, %eax
	jz 1f
	.endif
	.ifdef TPL_PLO			# debugging: non-COP1 opcodes [PLO, PHI) only
	movl c_insn, %eax
	shrl $26, %eax
	cmpl $0x11, %eax
	je 2f
	cmpl $TPL_PLO, %eax
	jb 1f
	cmpl $TPL_PHI, %eax
	jae 1f
2:
	.endif
	.ifdef TPL_NOFP
	movl c_insn, %eax
	shrl $26, %eax
	cmpl $0x11, %eax
	je 1f
	.endif
	call opt_tpl_before
	call emit_cur
	jmp opt_tpl_after
1:
	.endif
	call opt_flush
	call emit_cur
	jmp opt_after_tpl

# ---- lui r, hi ; (addiu|ori r, r, lo) | (load|store at lo(r))
.Llui:
	leal 4(%esi), %eax
	call not_leader
	jne .Lfz_none
	INSN_AT %ebx, 0
	movl %ebx, %ebp
	shrl $16, %ebp
	andl $31, %ebp			# ebp = r
	shll $16, %ebx			# ebx = hi << 16
	INSN_AT %edi, 1			# edi = second instruction
	movl %edi, %eax
	shrl $21, %eax
	andl $31, %eax			# its rs
	cmpl %ebp, %eax
	jne .Lfz_none
	testl %ebp, %ebp
	jz .Lfz_none
	movl %edi, %ecx
	shrl $26, %ecx			# opcode
	movl %edi, %edx
	shrl $16, %edx
	andl $31, %edx			# its rt
	cmpl $0x09, %ecx		# addiu r, r, lo
	je 1f
	cmpl $0x0D, %ecx		# ori r, r, lo
	je 2f
	jmp .Llui_mem
1:	movswl %di, %eax
	addl %ebx, %eax
	jmp 3f
2:	movzwl %di, %eax
	orl %ebx, %eax
3:	cmpl %ebp, %edx			# same register, not $sp/$fp
	jne .Lfz_none
	cmpl $29, %ebp
	jae .Lfz_none
	movl %eax, fv+K_ARG0*4
	leal gpr(,%ebp,8), %eax
	movl %eax, fv+K_ARG1*4
	movl $tpl_F_LIM, %eax
	call emit_tpl
	.ifdef DEBUG
	incl fz_st_li
	.endif
	addl $2, c_n
	movl $2, %eax
	jmp .Lfz_out
.Llui_mem:				# ecx = opcode, edx = rt, ebp = r, ebx = hi
	cmpl $29, %ebp
	jae .Lfz_none
	cmpl $29, %edx
	jae .Lfz_none
	movswl %di, %eax		# constant address in KSEG0 RDRAM?
	addl %ebx, %eax
	leal -KSEG0(%eax), %edi
	cmpl rdram_eff, %edi
	jae .Lfz_none
	movl %eax, %edi			# edi = address
	cmpl $0x23, %ecx
	je .Lfz_lw
	cmpl $0x21, %ecx
	je .Lfz_lh
	cmpl $0x25, %ecx
	je .Lfz_lhu
	cmpl $0x20, %ecx
	je .Lfz_lb
	cmpl $0x24, %ecx
	je .Lfz_lbu
	cmpl $0x2B, %ecx
	je .Lfz_sw
	cmpl $0x29, %ecx
	je .Lfz_sh
	cmpl $0x28, %ecx
	je .Lfz_sb
	jmp .Lfz_none
.Lfz_lw:
	testl $3, %edi
	jnz .Lfz_none
	movl $tpl_F_LW, %ecx
	jmp .Lfz_load
.Lfz_lh:
	testl $1, %edi
	jnz .Lfz_none
	xorl $2, %edi
	movl $tpl_F_LH, %ecx
	jmp .Lfz_load
.Lfz_lhu:
	testl $1, %edi
	jnz .Lfz_none
	xorl $2, %edi
	movl $tpl_F_LHU, %ecx
	jmp .Lfz_load
.Lfz_lb:
	xorl $3, %edi
	movl $tpl_F_LB, %ecx
	jmp .Lfz_load
.Lfz_lbu:
	xorl $3, %edi
	movl $tpl_F_LBU, %ecx
.Lfz_load:
	cmpl %ebp, %edx			# rt == r: the lui result is dead
	je 1f
	call fz_lui
1:	testl %edx, %edx		# load into $zero: nothing to write
	jz 2f
	movl %edi, fv+K_ARG0*4
	leal gpr(,%edx,8), %eax
	movl %eax, fv+K_ARG1*4
	movl %ecx, %eax
	call emit_tpl
2:	.ifdef DEBUG
	incl fz_st_abs
	.endif
	addl $2, c_n
	movl $2, %eax
	jmp .Lfz_out
.Lfz_sw:
	testl $3, %edi
	jnz .Lfz_none
	movl %edi, fv+K_ARG3*4
	movl $tpl_F_SW, %ecx
	jmp .Lfz_store
.Lfz_sh:
	testl $1, %edi
	jnz .Lfz_none
	movl %edi, fv+K_ARG3*4
	xorl $2, %edi
	movl $tpl_F_SH, %ecx
	jmp .Lfz_store
.Lfz_sb:
	movl %edi, fv+K_ARG3*4
	xorl $3, %edi
	movl $tpl_F_SB, %ecx
.Lfz_store:
	cmpl %ebp, %edx			# storing the lui result itself: leave it
	je .Lfz_none
	call fz_lui
	movl %edi, fv+K_ARG0*4
	leal gpr(,%edx,8), %eax
	movl %eax, fv+K_ARG1*4
	movl fv+K_ARG3*4, %eax		# &vtlb_w[page]
	shrl $12, %eax
	leal vtlb_w(,%eax,4), %eax
	movl %eax, fv+K_ARG2*4
	leal 4(%esi), %eax		# EPC of the store
	movl %eax, fv+K_EPC*4
	movl %ecx, %eax
	call emit_tpl
	.ifdef DEBUG
	incl fz_st_abs
	.endif
	addl $2, c_n
	movl $2, %eax
	jmp .Lfz_out

# fz_lui -- write the lui result (ebx) to gpr[ebp]; keeps ecx, edx
fz_lui:
	pushl %ecx
	pushl %edx
	movl %ebx, fv+K_ARG0*4
	leal gpr(,%ebp,8), %eax
	movl %eax, fv+K_ARG1*4
	movl $tpl_F_LIM, %eax
	call emit_tpl
	popl %edx
	popl %ecx
	ret

# emit_push(eax=register) / emit_pop(eax=register)
emit_push:
	cmpl $30, %eax
	je 1f
	testl %eax, %eax
	jz 2f
	leal gpr(,%eax,8), %eax
	movl %eax, fv+K_ARG0*4
	movl $tpl_F_PUSHM, %eax
	jmp emit_tpl
1:	movl $tpl_F_PUSHFP, %eax
	jmp emit_tpl
2:	movl $tpl_F_PUSH0, %eax
	jmp emit_tpl
emit_pop:
	cmpl $30, %eax
	je 1f
	leal gpr(,%eax,8), %eax
	movl %eax, fv+K_ARG0*4
	movl $tpl_F_POPM, %eax
	jmp emit_tpl
1:	movl $tpl_F_POPFP, %eax
	jmp emit_tpl

# fz_contiguous() -> eax = longest prefix of the run whose offsets, as a
# set, are distinct and contiguous (step 4)
fz_contiguous:
	pushl %ebx
	pushl %esi
	pushl %edi
	movl fz_n, %ebx
1:	testl %ebx, %ebx
	jz 9f
	movl fz_off, %esi		# min and max of the prefix
	movl %esi, %edi
	xorl %ecx, %ecx
2:	cmpl %ebx, %ecx
	jae 3f
	movl fz_off(,%ecx,4), %eax
	cmpl %esi, %eax
	jge 4f
	movl %eax, %esi
4:	cmpl %edi, %eax
	jle 5f
	movl %eax, %edi
5:	incl %ecx
	jmp 2b
3:	movl %edi, %eax			# contiguous and distinct <=> span == 4 (n-1)
	subl %esi, %eax
	leal -1(%ebx), %ecx
	shll $2, %ecx
	cmpl %ecx, %eax
	jne 6f
	xorl %ecx, %ecx			# distinct (n^2, n small)
7:	cmpl %ebx, %ecx
	jae 9f
	leal 1(%ecx), %edx
8:	cmpl %ebx, %edx
	jae 10f
	movl fz_off(,%ecx,4), %eax
	cmpl fz_off(,%edx,4), %eax
	je 6f
	incl %edx
	jmp 8b
10:	incl %ecx
	jmp 7b
6:	decl %ebx
	jmp 1b
9:	movl %ebx, %eax
	popl %edi
	popl %esi
	popl %ebx
	ret

# fz_sort_desc -- sort the run by offset, highest first (insertion sort)
fz_sort_desc:
	pushl %ebx
	pushl %esi
	movl $1, %ecx
1:	cmpl fz_n, %ecx
	jae 9f
	movl fz_off(,%ecx,4), %eax
	movl fz_reg(,%ecx,4), %esi
	movl %ecx, %edx
2:	testl %edx, %edx
	jz 3f
	movl fz_off-4(,%edx,4), %ebx
	cmpl %eax, %ebx
	jge 3f
	movl %ebx, fz_off(,%edx,4)
	movl fz_reg-4(,%edx,4), %ebx
	movl %ebx, fz_reg(,%edx,4)
	decl %edx
	jmp 2b
3:	movl %eax, fz_off(,%edx,4)
	movl %esi, fz_reg(,%edx,4)
	incl %ecx
	jmp 1b
9:	popl %esi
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
	pushl %eax			# (the top of RDRAM: rdram_eff)
	movl rdram_eff, %eax
	addl $KSEG0, %eax
	cmpl %eax, %edx
	jbe 2f
	movl %eax, %edx
2:	popl %eax
	movl %edx, win_hi
	T_MARK 7
	movl $0, nlead
	movl $0, nwork
	movl $0, ninsn
	call opt_reset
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
4:	call lmap_index
	T_MARK 0			# discovery
	movl %esi, unit_epc		# OS HLE: is the function a known no-op?
	call hle_probe
	call unit_liveness
	call unit_fliveness
	call unit_weights
	call opt_pick_homes
	T_MARK 1			# analysis
	movl nlead, %eax		# emission
	movl %eax, nlbl
	movl $0, nfx
	movl $0, nfb
	movl $0, inl_nd
	xorl %ebx, %ebx
5:	cmpl nlead, %ebx
	jae 6f
	movl jit_ptr, %eax		# blocks are contiguous: one falls into the next
	movl %eax, lbl_code(,%ebx,4)
	movl %ebx, %eax
	call emit_block
	incl %ebx
	jmp 5b
6:	T_MARK 2			# emission
	xorl %ebx, %ebx			# fallback copies of blocks with base checks
17:	cmpl nfb, %ebx
	jae 18f
	movl fb_lbl(,%ebx,4), %eax
	movl jit_ptr, %edx
	movl %edx, lbl_code(,%eax,4)
	movl $1, opt_fb
	movl fb_lead(,%ebx,4), %eax
	call emit_block
	movl $0, opt_fb
	incl %ebx
	jmp 17b
18:	T_MARK 3			# fallback copies
	xorl %ebx, %ebx			# fixups: rel32 = target - P + A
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
8:	xorl %ebx, %ebx			# entry stubs (cold): header word, jmp body
15:	cmpl nlead, %ebx
	jae 16f
	movl blk_in(,%ebx,4), %eax	# homes live there are loaded
	movl %eax, ent_live
	movl lead(,%ebx,4), %eax
	movl lbl_code(,%ebx,4), %edx
	call opt_entry
	movl %eax, ent_code(,%ebx,4)
	incl %ebx
	jmp 15b
16:	T_MARK 4			# fixups, entry stubs
	xorl %ebx, %ebx			# entries, write tracking, registry
	movl $0xFFFFFFFF, %esi		# lo
	xorl %edi, %edi			# hi
9:	cmpl nlead, %ebx
	jae 10f
	movl lead(,%ebx,4), %eax
	subl $KSEG0, %eax
	movl ent_code(,%ebx,4), %edx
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
	xorl %ebx, %ebx			# code inlined into it
13:	cmpl inl_nd, %ebx
	jae 14f
	movl inl_dl(,%ebx,4), %eax
	movl inl_dh(,%ebx,4), %edx
	subl $KSEG0, %eax
	subl $KSEG0, %edx
	call unit_dep
	incl %ebx
	jmp 13b
14:	movl $0, inl_nd
	call lmap_clear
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

# ------------------------------------------------------------------ dispatcher entry

# unit_entry(eax=pc in KSEG0 RDRAM) -> eax = code for pc
# Compiles the unit, then queued call targets (ahead of time).
	.globl unit_entry
unit_entry:
	pushl %ebx
	pushl %esi
	movl %eax, %esi
	.ifdef DEBUG			# compile time (rdtsc), for st_cc / st_ci
	cmpl $0, cpu_tsc
	je .Lcc0
	pushl %eax
	RDTSC
	movl %eax, cc_t0
	movl %edx, cc_t0+4
	popl %eax
.Lcc0:
	.endif
	cmpl $0, jit_full
	jne 1f
	movl jit_ptr, %eax
	cmpl jit_lim_res, %eax
	jae 1f
	movl cold_ptr, %eax
	cmpl cold_lim_res, %eax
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
	cmpl jit_lim_res, %eax
	jae 4f
	movl cold_ptr, %eax
	cmpl cold_lim_res, %eax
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
	.ifdef DEBUG
	cmpl $0, cpu_tsc
	je .Lcc1
	RDTSC
	subl cc_t0, %eax
	sbbl cc_t0+4, %edx
	addl %eax, st_cc
	adcl %edx, st_cc+4
.Lcc1:
	.endif
	leal -KSEG0(%esi), %edx
	movl blk_tab(%edx), %eax
	popl %esi
	popl %ebx
	ret

