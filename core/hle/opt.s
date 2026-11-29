# optn64 core: register-caching code generator for unit blocks.
#
# The template emitter (cpu.s emit_cur) keeps every guest GPR in gpr[] and
# loads/stores it around each instruction.  Inside a unit block this file
# compiles the common integer instructions itself, keeping guest registers
# in host registers (%ebx %esi %edi %ecx) and known constants (lui results,
# folded immediates) in the compiler only:
#
#   - ALU ops, immediates and shifts become one or two x86 instructions on
#     the cached registers; lui / addiu / ori chains fold to constants.
#   - loads and stores check the address once (KSEG0 RDRAM range for loads,
#     vtlb_w entry == 0 for stores, which also catches pages holding code)
#     and access host memory directly; the slow path sits inline after the
#     check, writes the cached state back, calls the template helper through
#     its thunk and reloads what the call clobbered.
#
# Anything else -- and every block edge -- writes the cache back first
# (opt_flush), so the template code around it sees gpr[] as before.  The
# result is instruction-for-instruction the same guest state as the
# templates, at the same block edges, so emulation stays bit-identical.
#
# Host registers: %eax and %edx are scratch for the generated code; %esp
# and %ebp stay guest $sp / $fp (pinned, never written back here).
# Compiler-side helpers preserve %ebx %esi %edi %ebp; arguments of the x86
# encoder are passed in the globals xo/xr/xm/xa/xi.

	.include "defs.inc"
	.include "rec_kinds.inc"

	.set KSEG0,		0x80000000
	.set RDRAM_SIZE,	0x00800000
					# x87 value cache: on unless NO_FPC=1 (values
					# kept on the stack have the x87 exponent range:
					# a single-precision underflow would round later
					# than per-op stores; none in the corpus)
	.ifndef OPTMASK			# debugging: classes to compile here
	.set OPTMASK, 0xFF		# 1 rr 2 imm 4 lui 8 slt 16 shift 32 load 64 store 128 nop-ops
	.endif
	.macro CLASS bit
	testl $\bit & ~OPTMASK, %esp	# (constant: always zero when enabled)
	.if (\bit & OPTMASK) == 0
	jmp .Lno
	.endif
	.endm
	.set EAX, 0
	.set ECX, 1
	.set EDX, 2
	.set EBX, 3
	.set ESP, 4
	.set EBP, 5
	.set ESI, 6
	.set EDI, 7

	.bss
	.balign 4
hg:	.space 8*4		# guest register held by host register h, -1 none
hd:	.space 8*4		# host register h differs from gpr[]
hage:	.space 8*4		# last use, for eviction
gh:	.space 32*4		# host register holding guest g, -1 none
gk:	.space 32*4		# 1: guest g holds the known constant gv[g]
gv:	.space 32*4
gkd:	.space 32*4		# constant not yet written to gpr[]
	.globl gkm
gkm:	.space 4		# registers with gk set (mask; gkd is a subset)
olock:	.space 4		# host registers the current instruction needs
oage:	.space 4
in_stub:	.space 4	# emitting a slow path: not counted in c_host
xo:	.space 4		# encoder arguments: opcode (0x0Fxx: two bytes)
xr:	.space 4		#   ModRM reg field
xm:	.space 4		#   ModRM r/m register (or base)
xa:	.space 4		#   absolute address / displacement
xi:	.space 4		#   immediate
	# current instruction fields
o_rs:	.space 4
o_rt:	.space 4
o_rd:	.space 4
o_sa:	.space 4
o_imm:	.space 4		# sign-extended
o_uimm:	.space 4		# zero-extended
o_aop:	.space 4		# x86 ALU /n
o_H:	.space 4
o_B:	.space 4
o_P1:	.space 4
o_P2:	.space 4
o_kind:	.space 4
	.globl o_fmask, o_liveout
o_fmask:	.space 4	# registers an edge write-back keeps (liveness)
o_liveout:	.space 4	# live at the end of the block being compiled
	.globl o_fliveout
o_fliveout:	.space 4	# FPRs live at its end
o_fpd:	.space 4		# FPR destination of a load (lwc1), else 0
o_fpv:	.space 4		# FPR value of a store (swc1), else 0
o_skip:	.space 4
o_akind: .space 4
o_aval:	.space 4
o_bkind: .space 4
o_bval:	.space 4
	.ifdef DEBUG
	.globl op_st_ins, op_st_fl
op_st_ins:	.space 4	# instructions compiled here
op_st_fl:	.space 4	# instructions left to templates
	.endif

	.section .rodata
alloc_order:	.long EBX, ESI, EDI, ECX
	.text

# ------------------------------------------------------------------ emission

# OB / OD: one byte (al) / dword (eax) at jit_ptr, inline (clobber edx)
	.macro OB
	movl jit_ptr, %edx
	movb %al, (%edx)
	incl jit_ptr
	.endm
	.macro OD
	movl jit_ptr, %edx
	movl %eax, (%edx)
	addl $4, jit_ptr
	.endm
# ob(al) / od(eax): the same as calls
ob:	movl jit_ptr, %edx
	movb %al, (%edx)
	incl %edx
	movl %edx, jit_ptr
	ret
od:	movl jit_ptr, %edx
	movl %eax, (%edx)
	addl $4, %edx
	movl %edx, jit_ptr
	ret

# count() -- one more host instruction on the fast path
count:
	cmpl $0, in_stub
	jne 1f
	incl c_host
	pushl %eax
	movl o_cat, %eax
	incl c_cat(,%eax,4)
	popl %eax
1:	ret

# The encoder writes each instruction with whole stores at jit_ptr (held
# in %edx inside a primitive, advanced once).  Stores may write a few bytes
# past the instruction: they are overwritten by the next one (the code
# areas keep slack at their ends).
	.macro CNT			# one host instruction (not in a stub)
	cmpl $0, in_stub
	jne .Lcnt\@
	incl c_host
	movl o_cat, %edx
	incl c_cat(,%edx,4)
.Lcnt\@:
	.endm

# OPB -- %eax = opcode bytes in memory order, %ecx = their count (1, 2)
	.macro OPB
	movl xo, %eax
	movl $1, %ecx
	cmpl $0xFF, %eax
	jbe .Lopb\@
	xchgb %al, %ah			# 0F xx: high byte first
	movl $2, %ecx
.Lopb\@:
	.endm

# e_op -- opcode xo (one byte, or two, high first)
e_op:
	CNT
	OPB
	movl jit_ptr, %edx
	movl %eax, (%edx)
	addl %ecx, jit_ptr
	ret

# E_RR: xo, ModRM(11, xr, xm)
E_RR:
	CNT
	OPB
	movl jit_ptr, %edx
	movl %eax, (%edx)
	addl %ecx, %edx
	movl xr, %eax
	shll $3, %eax
	orl xm, %eax
	orl $0xC0, %eax
	movb %al, (%edx)
	incl %edx
	movl %edx, jit_ptr
	ret

# E_RA: xo, ModRM(00, xr, 101), disp32 xa
E_RA:
	CNT
	OPB
	movl jit_ptr, %edx
	movl %eax, (%edx)
	addl %ecx, %edx
	movl xr, %eax
	shll $3, %eax
	orl $5, %eax
	movb %al, (%edx)
	movl xa, %eax
	movl %eax, 1(%edx)
	addl $5, %edx
	movl %edx, jit_ptr
	ret

# E_RM: xo, ModRM(xr, [xm + xa]) with the short forms (SIB for %esp)
E_RM:
	CNT
	OPB
	pushl %ebx
	movl jit_ptr, %edx
	movl %eax, (%edx)
	addl %ecx, %edx
	movl xr, %eax			# ModRM without mod
	shll $3, %eax
	orl xm, %eax
	movl xa, %ecx
	testl %ecx, %ecx
	jnz 1f
	cmpl $EBP, xm
	je 1f
	xorl %ebx, %ebx			# mod 00: no displacement
	jmp 3f
1:	leal 128(%ecx), %ebx
	cmpl $256, %ebx
	jae 2f
	orl $0x40, %eax			# mod 01: disp8
	movl $1, %ebx
	jmp 3f
2:	orl $0x80, %eax			# mod 10: disp32
	movl $4, %ebx
3:	movb %al, (%edx)
	incl %edx
	cmpl $ESP, xm
	jne 4f
	movb $0x24, (%edx)		# SIB for %esp
	incl %edx
4:	movl %ecx, (%edx)		# the displacement (its bytes, if any)
	addl %ebx, %edx
	movl %edx, jit_ptr
	popl %ebx
	ret

# E_RI: ALU /xr on register xm with immediate xi (83 ib or 81 id)
E_RI:
	movl xi, %eax			# short forms (the emitted code never
	movl xr, %edx			# reads CF / AF after an ALU immediate,
	cmpl $7, %edx			# nor flags after an and)
	jne 11f
	testl %eax, %eax		# cmp $0 -> test r, r (same CF/ZF/SF/OF)
	jnz 10f
	movl $0x85, xo
	jmp 18f
11:	cmpl $4, %edx			# and $0xFF / $0xFFFF -> movzx
	jne 12f
	cmpl $0xFFFF, %eax
	je 13f
	cmpl $0xFF, %eax
	jne 10f
	cmpl $EBX, xm			# (byte registers only)
	ja 10f
	movl $0x0FB6, xo
	jmp 14f
13:	movl $0x0FB7, xo
14:
18:	pushl xr			# ModRM r = r/m = xm; xr kept
	movl xm, %eax
	movl %eax, xr
	call E_RR
	popl xr
	ret
12:	testl %edx, %edx		# add / sub $+-1 -> inc / dec
	jz 15f
	cmpl $5, %edx
	jne 10f
	negl %eax
15:	cmpl $1, %eax
	je 16f
	cmpl $-1, %eax
	jne 10f
	movl $0x48, %eax		# dec
	jmp 17f
16:	movl $0x40, %eax		# inc
17:	addl xm, %eax
	movl %eax, xo
	jmp e_op
10:	movl xi, %eax
	addl $128, %eax
	cmpl $256, %eax
	jae 1f
	movl $0x83, xo
	call E_RR
	movl xi, %eax
	OB
	ret
1:	movl $0x81, xo
	call E_RR
	movl xi, %eax
	OD
	ret

# E_AI: ALU /xr on absolute xa with immediate xi
E_AI:
	movl xi, %eax
	addl $128, %eax
	cmpl $256, %eax
	jae 1f
	movl $0x83, xo
	call E_RA
	movl xi, %eax
	OB
	ret
1:	movl $0x81, xo
	call E_RA
	movl xi, %eax
	OD
	ret

# mov_ri(eax=reg, edx=imm)
mov_ri:
	testl %edx, %edx		# 0: xorl r, r (no emitted flag reader
	jnz 1f				# follows a register load)
	pushl xr
	pushl xm
	movl $0x31, xo
	movl %eax, xr
	movl %eax, xm
	call E_RR
	popl xm
	popl xr
	ret
1:	pushl %edx
	addl $0xB8, %eax
	movl %eax, xo
	call e_op
	popl %eax
	OD
	ret

# store_g(eax=host reg, edx=guest) -- movl %h, gpr[g]
store_g:
	pushl o_cat
	movl $1, o_cat
	call store_g_
	popl o_cat
	ret
store_g_:
	movl %eax, xr
	leal gpr(,%edx,8), %eax
	movl %eax, xa
	movl $0x89, xo
	jmp E_RA

# load_g(eax=host reg, edx=guest) -- movl gpr[g], %h
load_g:
	pushl o_cat
	movl $1, o_cat
	call load_g_
	popl o_cat
	ret
load_g_:
	movl %eax, xr
	leal gpr(,%edx,8), %eax
	movl %eax, xa
	movl $0x8B, xo
	jmp E_RA

# storei_g(eax=guest, edx=imm) -- movl $imm, gpr[g]
storei_g:
	pushl o_cat
	movl $1, o_cat
	call storei_g_
	popl o_cat
	ret
storei_g_:
	pushl %edx
	leal gpr(,%eax,8), %eax
	pushl %eax
	movl $0xC7, xo
	call e_op
	movl $0x05, %eax
	OB
	popl %eax
	OD
	popl %eax
	OD
	ret

# jcc32(eax=cc) -> eax = address of the rel32 to patch (0F 8x)
jcc32:
	addl $0x0F80, %eax
	movl %eax, xo
	call e_op
	movl jit_ptr, %eax
	pushl %eax
	xorl %eax, %eax
	OD
	popl %eax
	ret
# jmp32() -> eax = address of the rel32 to patch
jmp32:
	movl $0xE9, xo
	call e_op
	movl jit_ptr, %eax
	pushl %eax
	xorl %eax, %eax
	OD
	popl %eax
	ret
# patch_here(eax=rel32 address) -- the jump lands at jit_ptr
patch_here:
	movl jit_ptr, %edx
	subl %eax, %edx
	subl $4, %edx
	movl %edx, (%eax)
	ret
# call32(eax=target)
call32:
	pushl %eax
	movl $0xE8, xo
	call e_op
	popl %eax
	movl jit_ptr, %edx
	subl %edx, %eax
	subl $4, %eax
	OD
	ret

# ------------------------------------------------------------------ register cache

# Homes: per unit, the guest registers used most (discovery counts them)
# live in %ebx/%esi/%edi for the whole unit.  Entry stubs load them,
# internal edges keep them, exits / yields / slow paths / template code
# write the dirty ones back (template code that may write one reloads it).
# A home holding a known constant (gk) has a stale register until the
# constant is materialised.
	.ifndef NHOME
	.set NHOME,	1		# homes per unit (of %ebx %esi %edi)
	.endif
	.ifndef HOME_MIN
	.set HOME_MIN,	4
	.endif		# uses in the unit to deserve a home
	.bss
ohome:	.space 4		# host registers that are homes (mask)
	.globl hdef
hdef:	.space 4		# guest registers written in the unit (mask)
	.globl ucnt, ent_live
ucnt:	.space 32*4		# guest register uses in the unit (loop-weighted)
ent_live:	.space 4	# entry stub being made: registers live there
home_unit:	.space 4
	.section .rodata
home_regs:	.long EBX, ESI, EDI
	.text

# opt_reset -- empty cache, no homes (unit start, before discovery)
	.globl opt_reset
opt_reset:
	xorl %ecx, %ecx
1:	movl $-1, hg(,%ecx,4)
	movl $0, hd(,%ecx,4)
	incl %ecx
	cmpl $8, %ecx
	jb 1b
	xorl %ecx, %ecx
2:	movl $-1, gh(,%ecx,4)
	movl $0, gk(,%ecx,4)
	btrl %ecx, gkm
	movl $0, gkd(,%ecx,4)
	movl $0, ucnt(,%ecx,4)
	incl %ecx
	cmpl $32, %ecx
	jb 2b
	movl $29, hg+ESP*4
	movl $30, hg+EBP*4
	movl $ESP, gh+29*4
	movl $EBP, gh+30*4
	movl $0, olock
	movl $0, ohome
	movl $0, hdef
	movl $3, o_cat
	movl $-2, o_fmask
	movl $0, in_stub
	movl $-1, o_skip
	movl $-1, o_ffmask
	movl $0, lzc
	ret

# opt_count(eax=insn) -- discovery saw this instruction (keeps registers)
	.globl opt_count
opt_count:
	pushl %eax
	pushl %ecx
	pushl %edx
	movl %eax, %ecx
	shrl $21, %ecx
	andl $31, %ecx
	incl ucnt(,%ecx,4)
	movl %eax, %ecx
	shrl $16, %ecx
	andl $31, %ecx
	incl ucnt(,%ecx,4)
	testl $0xFC000000, %eax
	jnz 1f
	movl %eax, %ecx
	shrl $11, %ecx
	andl $31, %ecx
	incl ucnt(,%ecx,4)
1:	call insn_dest
	btsl %eax, hdef
	popl %edx
	popl %ecx
	popl %eax
	ret

# opt_pick_homes -- after discovery: the most used registers get homes
	.globl opt_pick_homes
opt_pick_homes:
	pushl %ebx
	pushl %esi
	.ifdef HOME_LO			# debugging: homes for units [HOME_LO, HOME_HI)
	incl home_unit
	cmpl $HOME_LO, home_unit
	jbe 9f
	cmpl $HOME_HI, home_unit
	ja 9f
	.endif
	movl $0, ucnt			# never $zero, $sp, $fp
	movl $0, ucnt+29*4
	movl $0, ucnt+30*4
	xorl %esi, %esi			# home index
1:	cmpl $NHOME, %esi
	jae 9f
	xorl %ebx, %ebx			# best register
	movl $HOME_MIN-1, %edx
	movl $1, %ecx
2:	cmpl ucnt(,%ecx,4), %edx
	jae 3f
	movl ucnt(,%ecx,4), %edx
	movl %ecx, %ebx
3:	incl %ecx
	cmpl $32, %ecx
	jb 2b
	testl %ebx, %ebx
	jz 9f
	movl $0, ucnt(,%ebx,4)
	movl home_regs(,%esi,4), %eax
	movl %ebx, hg(,%eax,4)
	movl %eax, gh(,%ebx,4)
	btsl %eax, ohome
	incl %esi
	jmp 1b
9:
	.ifdef HOME_LO
	cmpl $HOME_HI, home_unit
	jne 10f
	DMSG "homes: unit "
	DHEX lead
	DMSG " .. "
	movl nlead, %eax
	movl lead-4(,%eax,4), %eax
	DHEX %eax
	DMSG " ebx="
	DHEX hg+EBX*4
	DMSG " esi="
	DHEX hg+ESI*4
	DNL
10:
	.endif
	popl %esi
	popl %ebx
	ret

# opt_block_start -- a block body begins: homes hold their registers,
# dirty if the unit writes them anywhere (unknown path here)
	.globl opt_block_start
opt_block_start:
	movl $0, gok			# no base checks unless this block emits them
	movl $0, fpn			# x87 stack empty, double precision
	movl $0, fppc
	movl $0, lzc			# no remembered loads
	movl $-1, o_ffmask
	xorl %ecx, %ecx
1:	btl %ecx, ohome
	jnc 2f
	movl hg(,%ecx,4), %eax
	xorl %edx, %edx
	btl %eax, hdef
	adcl $0, %edx
	movl %edx, hd(,%ecx,4)
2:	incl %ecx
	cmpl $8, %ecx
	jb 1b
3:	bsfl gkm, %ecx			# forget the constants
	jz 4f
	btrl %ecx, gkm
	movl $0, gk(,%ecx,4)
	movl $0, gkd(,%ecx,4)
	jmp 3b
4:	movl $0, olock
	ret

# touch(eax=host reg)
touch:
	incl oage
	movl oage, %edx
	movl %edx, hage(,%eax,4)
	ret

# lock(eax=host reg)
lock:
	btsl %eax, olock
	ret

# h_evict(eax=host reg, not a home) -- write back if dirty, unlink
h_evict:
	pushl %ebx
	movl %eax, %ebx
	movl hg(,%ebx,4), %edx
	testl %edx, %edx
	js 9f
	cmpl $0, hd(,%ebx,4)
	je 1f
	.ifndef NO_LMASK
	btl %edx, o_fmask		# dead from here: no write-back
	jnc 1f
	.endif
	pushl %edx
	movl %ebx, %eax
	call store_g
	popl %edx
1:	movl $-1, gh(,%edx,4)
	movl $0, gkd(,%edx,4)		# memory is current now
	movl $-1, hg(,%ebx,4)
	movl $0, hd(,%ebx,4)
9:	popl %ebx
	ret

# h_alloc() -> eax = a free host register: not locked, not a home
# (evicts the least recently used one)
h_alloc:
	pushl %ebx
	pushl %esi
	movl olock, %ecx
	orl ohome, %ecx
	xorl %ebx, %ebx
1:	movl alloc_order(,%ebx,4), %eax
	btl %eax, %ecx
	jc 2f
	cmpl $-1, hg(,%eax,4)
	je 8f
2:	incl %ebx
	cmpl $4, %ebx
	jb 1b
	movl $-1, %esi			# LRU among the others
	xorl %ebx, %ebx
	movl $0x7FFFFFFF, %edx
3:	movl alloc_order(,%ebx,4), %eax
	btl %eax, %ecx
	jc 4f
	cmpl hage(,%eax,4), %edx
	jbe 4f
	movl hage(,%eax,4), %edx
	movl %eax, %esi
4:	incl %ebx
	cmpl $4, %ebx
	jb 3b
	testl %esi, %esi		# all locked: take a locked one anyway (callers
	jns 5f				# re-read operand locations after allocating)
	movl ohome, %ecx
	xorl %ebx, %ebx
	jmp 3b
5:	movl %esi, %eax
	pushl %eax
	call h_evict
	popl %eax
8:	pushl %eax
	call touch
	popl %eax
	popl %esi
	popl %ebx
	ret

# g_read(eax=guest != 0) -> eax = host register holding its value
g_read:
	pushl %ebx
	movl %eax, %ebx
	cmpl $0, gk(,%ebx,4)
	jne 1f
	movl gh(,%ebx,4), %eax
	testl %eax, %eax
	jns 9f
	call h_alloc			# from memory
	movl %ebx, hg(,%eax,4)
	movl %eax, gh(,%ebx,4)
	movl $0, hd(,%eax,4)
	pushl %eax
	movl %ebx, %edx
	call load_g
	popl %eax
	jmp 9f
1:	movl gh(,%ebx,4), %eax		# constant: materialise
	testl %eax, %eax
	jns 2f
	call h_alloc
	movl %ebx, hg(,%eax,4)
	movl %eax, gh(,%ebx,4)
	movl gkd(,%ebx,4), %edx		# dirtiness moves along
	movl %edx, hd(,%eax,4)
	jmp 3f
2:	movl $1, hd(,%eax,4)		# a home
3:	pushl %eax
	movl gv(,%ebx,4), %edx
	call mov_ri
	popl %eax
	movl $0, gk(,%ebx,4)
	btrl %ebx, gkm
	movl $0, gkd(,%ebx,4)
9:	pushl %eax
	call touch
	popl %eax
	popl %ebx
	ret

# g_write(eax=guest != 0) -> eax = host register that will hold its new value
g_write:
	pushl %ebx
	movl %eax, %ebx
	call lz_base			# remembered loads through it: now
	btrl %ebx, gok			# a guarded base changes: checks per access
	movl $0, gk(,%ebx,4)
	btrl %ebx, gkm
	movl $0, gkd(,%ebx,4)
	movl gh(,%ebx,4), %eax
	testl %eax, %eax
	jns 1f
	call h_alloc
	movl %ebx, hg(,%eax,4)
	movl %eax, gh(,%ebx,4)
1:	movl $1, hd(,%eax,4)
	pushl %eax
	call touch
	popl %eax
	popl %ebx
	ret

# g_const(eax=guest, edx=value) -- guest register now holds a constant
g_const:
	testl %eax, %eax
	jz 9f
	pushl %eax
	pushl %edx
	call lz_base
	popl %edx
	popl %eax
	btrl %eax, gok
	cmpl $29, %eax
	je 2f
	cmpl $30, %eax
	je 2f
	movl gh(,%eax,4), %ecx
	testl %ecx, %ecx
	js 1f
	btl %ecx, ohome			# a home keeps its register (stale now)
	jc 1f
	movl $-1, hg(,%ecx,4)		# its old register value is dead
	movl $0, hd(,%ecx,4)
	movl $-1, gh(,%eax,4)
1:	movl $1, gk(,%eax,4)
	btsl %eax, gkm
	movl %edx, gv(,%eax,4)
	movl $1, gkd(,%eax,4)
9:	ret
2:	movl gh(,%eax,4), %eax		# $sp / $fp: into the pinned register
	jmp mov_ri

# g_src(eax=guest) -> ecx = kind (0 reg, 1 imm, 2 mem), edx = value
g_src:
	testl %eax, %eax
	jz 3f
	cmpl $0, gk(,%eax,4)
	jne 1f
	movl gh(,%eax,4), %edx
	testl %edx, %edx
	js 2f
	pushl %edx
	pushl %eax
	movl %edx, %eax
	call touch
	popl %eax
	popl %edx
	xorl %ecx, %ecx
	ret
1:	movl gv(,%eax,4), %edx
	movl $1, %ecx
	ret
2:	leal gpr(,%eax,8), %edx
	movl $2, %ecx
	ret
3:	xorl %edx, %edx
	movl $1, %ecx
	ret

# opt_flush_local -- internal edges: write back and forget everything but
# the homes; constants of homes go into their registers
	.globl opt_flush_local
opt_flush_local:
	call fp_flush
	pushl %ebx
	xorl %ebx, %ebx
1:	cmpl $ESP, %ebx
	je 2f
	cmpl $EBP, %ebx
	je 2f
	btl %ebx, ohome
	jc 2f
	movl %ebx, %eax
	call h_evict
2:	incl %ebx
	cmpl $8, %ebx
	jb 1b
	pushl gkm			# registers holding constants only
3:	bsfl (%esp), %ebx
	jz 7f
	btrl %ebx, (%esp)
	cmpl $29, %ebx
	je 4f
	cmpl $30, %ebx
	je 4f
	cmpl $0, gk(,%ebx,4)
	je 4f
	movl gh(,%ebx,4), %eax
	testl %eax, %eax
	js 5f
	movl $1, hd(,%eax,4)		# a home: materialise
	movl gv(,%ebx,4), %edx
	call mov_ri
	jmp 6f
5:	cmpl $0, gkd(,%ebx,4)
	je 6f
	.ifndef NO_LMASK
	btl %ebx, o_fmask
	jnc 6f
	.endif
	movl %ebx, %eax
	movl gv(,%ebx,4), %edx
	call storei_g
6:	movl $0, gk(,%ebx,4)
	btrl %ebx, gkm
	movl $0, gkd(,%ebx,4)
4:	jmp 3b
7:	addl $4, %esp
	movl $0, olock
	popl %ebx
	ret

# opt_flush -- before template code and exits: also write the dirty homes
# back (they stay valid in their registers)
	.globl opt_flush
opt_flush:
	call opt_flush_local
	pushl %ebx
	xorl %ebx, %ebx
1:	btl %ebx, ohome
	jnc 2f
	cmpl $0, hd(,%ebx,4)
	je 2f
	movl %ebx, %eax
	movl hg(,%ebx,4), %edx
	call store_g
	movl $0, hd(,%ebx,4)
2:	incl %ebx
	cmpl $8, %ebx
	jb 1b
	popl %ebx
	ret

# opt_after_tpl -- template code ran: reload a home it may have written
	.globl opt_after_tpl
opt_after_tpl:
	movl c_insn, %eax
	call insn_dest
	testl %eax, %eax
	jz 9f
	btrl %eax, gok
	movl gh(,%eax,4), %ecx
	testl %ecx, %ecx
	js 9f
	btl %ecx, ohome
	jnc 9f
	movl $0, hd(,%ecx,4)
	movl %eax, %edx
	movl %ecx, %eax
	jmp load_g
9:	ret

# opt_reload_homes -- gpr[] was written behind the cache (epilogue pops)
	.globl opt_reload_homes
opt_reload_homes:
	movl $0, gok			# (epilogue pops wrote gpr[])
	pushl %ebx
	xorl %ebx, %ebx
1:	btl %ebx, ohome
	jnc 2f
	movl $0, hd(,%ebx,4)
	movl %ebx, %eax
	movl hg(,%ebx,4), %edx
	call load_g
2:	incl %ebx
	cmpl $8, %ebx
	jb 1b
	popl %ebx
	ret

# store_homes / load_homes -- every home written in the unit to gpr[] /
# every home from gpr[] (yields and entry stubs)
store_homes:
	pushl %ebx
	xorl %ebx, %ebx
1:	btl %ebx, ohome
	jnc 2f
	movl hg(,%ebx,4), %edx
	btl %edx, hdef
	jnc 2f
	movl %ebx, %eax
	call store_g
2:	incl %ebx
	cmpl $8, %ebx
	jb 1b
	popl %ebx
	ret
load_homes:
	pushl %ebx
	xorl %ebx, %ebx
1:	btl %ebx, ohome
	jnc 2f
	movl hg(,%ebx,4), %edx
	btl %edx, ent_live		# dead on entry: no load
	jnc 2f
	movl %ebx, %eax
	call load_g
2:	incl %ebx
	cmpl $8, %ebx
	jb 1b
	popl %ebx
	ret

# opt_sync -- write the dirty state back without forgetting it (slow paths)
opt_sync:
	call fp_sync
	call fp_save
	pushl %ebx
	xorl %ebx, %ebx
1:	cmpl $ESP, %ebx
	je 2f
	cmpl $EBP, %ebx
	je 2f
	cmpl o_skip, %ebx
	je 2f
	movl hg(,%ebx,4), %edx
	testl %edx, %edx
	js 2f
	cmpl $0, gk(,%edx,4)		# stale home under a constant
	jne 2f
	cmpl $0, hd(,%ebx,4)
	je 2f
	movl %ebx, %eax
	call store_g
2:	incl %ebx
	cmpl $8, %ebx
	jb 1b
	pushl gkm
3:	bsfl (%esp), %ebx
	jz 5f
	btrl %ebx, (%esp)
	cmpl $29, %ebx
	je 3b
	cmpl $30, %ebx
	je 3b
	cmpl $0, gkd(,%ebx,4)
	je 3b
	movl %ebx, %eax
	movl gv(,%ebx,4), %edx
	call storei_g
	jmp 3b
5:	addl $4, %esp
	popl %ebx
	ret

# reload_ecx -- after a helper call: %ecx's guest register from gpr[]
reload_ecx:
	movl hg+ECX*4, %edx
	testl %edx, %edx
	js 1f
	movl $ECX, %eax
	jmp load_g
1:	ret

# ------------------------------------------------------------------ operands

# mov_desc(eax=host reg, ecx=kind, edx=value) -- %h <- operand
mov_desc:
	cmpl $1, %ecx
	je mov_ri
	ja 1f
	cmpl %eax, %edx
	je 9f
	movl %edx, xr
	movl %eax, xm
	movl $0x89, xo
	jmp E_RR
1:	movl %eax, xr
	movl %edx, xa
	movl $0x8B, xo
	jmp E_RA
9:	ret

# alu_desc(eax=host reg, ecx=kind, edx=value) -- ALU o_aop %h, operand
alu_desc:
	cmpl $1, %ecx
	je 2f
	ja 1f
	movl %edx, xr			# op r/m32(h), r32
	movl %eax, xm
	movl o_aop, %eax
	shll $3, %eax
	orl $1, %eax
	movl %eax, xo
	jmp E_RR
1:	movl %eax, xr			# op r32(h), m32
	movl %edx, xa
	movl o_aop, %eax
	shll $3, %eax
	orl $3, %eax
	movl %eax, xo
	jmp E_RA
2:	movl %eax, xm
	movl %edx, xi
	movl o_aop, %eax
	movl %eax, xr
	jmp E_RI

# ------------------------------------------------------------------ instructions

# opt_insn -- compile the current instruction (c_insn, c_epc) if this file
# handles it -> eax = 1, else 0 (nothing emitted)
	.globl opt_insn
opt_insn:
	pushl %ebx
	pushl %esi
	pushl %edi
	movl $0, olock
	movl $0, o_fpd
	movl $0, o_fpv
	movl c_insn, %ebx
	movl %ebx, %eax
	shrl $21, %eax
	andl $31, %eax
	movl %eax, o_rs
	movl %ebx, %eax
	shrl $16, %eax
	andl $31, %eax
	movl %eax, o_rt
	movl %ebx, %eax
	shrl $11, %eax
	andl $31, %eax
	movl %eax, o_rd
	movl %ebx, %eax
	shrl $6, %eax
	andl $31, %eax
	movl %eax, o_sa
	movswl %bx, %eax
	movl %eax, o_imm
	movzwl %bx, %eax
	movl %eax, o_uimm
	movl %ebx, %eax
	shrl $26, %eax
	jz .Lspecial
	cmpl $0x11, %eax
	je .Lcop1
	cmpl $0x31, %eax
	je .Llwc1
	cmpl $0x39, %eax
	je .Lswc1
	cmpl $0x37, %eax
	je .Lld
	cmpl $0x3F, %eax
	je .Lsd
	cmpl $0x08, %eax
	jb .Lno
	cmpl $0x0F, %eax
	jbe .Limm
	cmpl $0x20, %eax
	jb .Lno
	cmpl $0x2F, %eax
	je .Lyes			# CACHE: nothing (write tracking covers it)
	ja .Lno
	jmp .Lmem

.Lspecial:
	movl %ebx, %eax
	andl $63, %eax
	cmpl $0x0F, %eax		# SYNC
	je .Lyes
	cmpl $0x00, %eax
	je .Lsll
	cmpl $0x02, %eax
	je .Lsrl
	cmpl $0x03, %eax
	je .Lsra
	cmpl $0x20, %eax
	jb .Lno
	cmpl $0x27, %eax
	jbe .Lrr
	cmpl $0x2A, %eax
	je .Lslt
	cmpl $0x2B, %eax
	je .Lslt
	cmpl $0x2D, %eax
	je .Ldaddu
	jmp .Lno

.Lyes:
	.ifdef DEBUG
	incl op_st_ins
	.endif
	movl $1, %eax
	jmp .Lout
.Lno:
	.ifdef DEBUG
	incl op_st_fl
	.endif
	xorl %eax, %eax
.Lout:
	movl $0, olock
	popl %edi
	popl %esi
	popl %ebx
	ret

# ---- R-type ALU: add addu sub subu and or xor nor (funct 0x20..0x27)
.Lrr:
	CLASS 1
	cmpl $0, o_rd
	je .Lyes
	movl %eax, %edi			# funct
	andl $7, %eax
	movl rr_aop(,%eax,4), %eax
	movl %eax, o_aop
	movl o_rs, %eax			# both constant: fold
	call g_src
	movl %ecx, o_akind
	movl %edx, o_aval
	movl o_rt, %eax
	call g_src
	movl %ecx, o_bkind
	movl %edx, o_bval
	cmpl $1, o_akind
	jne 1f
	cmpl $1, o_bkind
	jne 1f
	movl o_aval, %eax
	movl o_bval, %edx
	movl %edi, %ecx
	andl $7, %ecx
	call fold_rr
	movl %eax, %edx
	movl o_rd, %eax
	call g_const
	jmp .Lyes
1:	movl %edi, %ecx			# commutative unless sub/subu
	andl $7, %ecx
	cmpl $2, %ecx
	je 2f
	cmpl $3, %ecx
	je 2f
	movl o_rd, %eax			# rd == rt != rs: swap the operands
	cmpl o_rt, %eax
	jne 3f
	cmpl o_rs, %eax
	je 3f
	movl o_rs, %eax
	movl o_rt, %edx
	movl %edx, o_rs
	movl %eax, o_rt
	jmp 3f
2:	movl o_rd, %eax			# subtract into rt: rd = -(rt - rs)
	cmpl o_rt, %eax
	jne 3f
	cmpl o_rs, %eax
	je 3f
	movl o_rt, %eax
	call g_read
	movl %eax, %esi
	call lock
	movl o_rd, %eax
	call g_write			# same register (rd == rt)
	movl o_rs, %eax
	call g_src
	movl %esi, %eax
	movl $5, o_aop
	call alu_desc			# rt - rs
	movl $0xF7, xo			# neg
	movl $3, xr
	movl %esi, xm
	call E_RR
	jmp .Lyes
3:	movl o_rs, %eax			# rd = rs op rt, rd != rt (or all equal)
	cmpl o_rd, %eax
	jne 4f
	call g_read			# in place
	call lock
	movl o_rd, %eax
	call g_write
	movl %eax, %esi
	jmp 5f
4:	movl o_rs, %eax			# lea for add of two registers
	call g_src
	testl %ecx, %ecx
	jnz 6f
	cmpl $0, o_aop
	jne 6f
	movl %edx, %eax
	call lock
	pushl %edx
	movl o_rt, %eax
	call g_src
	popl %eax
	testl %ecx, %ecx
	jnz 7f
	cmpl %eax, %edx			# same register twice: generic path
	je 7f
	pushl %eax
	pushl %edx
	movl %edx, %eax
	call lock
	movl o_rd, %eax
	call g_write
	movl %eax, %esi
	popl %edx			# rt reg
	popl %ecx			# rs reg
	call lea_rr			# esi = ecx + edx
	jmp .Lnor
7:	movl o_rd, %eax			# rs in a register, rt not
6:	movl o_rs, %eax
	call g_src
	testl %ecx, %ecx
	jnz 8f
	movl %edx, %eax
	call lock
8:	movl o_rt, %eax
	call g_src
	testl %ecx, %ecx
	jnz 9f
	movl %edx, %eax
	call lock
9:	movl o_rd, %eax
	call g_write
	movl %eax, %esi
	call lock
	movl o_rs, %eax
	call g_src
	movl %esi, %eax
	call mov_desc
5:	movl o_rt, %eax
	call g_src
	movl %esi, %eax
	call alu_desc
.Lnor:
	movl %edi, %eax
	andl $7, %eax
	cmpl $7, %eax			# nor: not afterwards
	jne .Lyes
	movl $0xF7, xo
	movl $2, xr
	movl %esi, xm
	call E_RR
	jmp .Lyes

# lea_rr(esi=dst, ecx=base, edx=index) -- leal (%ecx,%edx), %esi
# (callers avoid base = index = %esp)
lea_rr:
	cmpl $ESP, %edx			# %esp cannot be an index
	jne 1f
	xchgl %ecx, %edx
1:	cmpl $EBP, %ecx			# base %ebp only with a displacement
	jne 2f
	cmpl $EBP, %edx
	je 2f
	xchgl %ecx, %edx
2:	pushl %edx
	pushl %ecx
	movl $0x8D, xo
	call e_op
	movl %esi, %eax			# ModRM mod reg=dst rm=100 (SIB)
	shll $3, %eax
	orl $4, %eax
	cmpl $EBP, (%esp)
	jne 3f
	orl $0x40, %eax
3:	call ob
	popl %ecx
	popl %edx
	movl %edx, %eax			# SIB: scale 1, index, base
	shll $3, %eax
	orl %ecx, %eax
	OB
	cmpl $EBP, %ecx
	jne 4f
	xorl %eax, %eax
	OB
4:	ret

# fold_rr(eax=a, edx=b, ecx=funct & 7) -> eax
fold_rr:
	cmpl $2, %ecx
	jb 1f
	cmpl $4, %ecx
	jb 2f
	je 3f
	cmpl $5, %ecx
	je 4f
	cmpl $6, %ecx
	je 5f
	orl %edx, %eax
	notl %eax
	ret
1:	addl %edx, %eax
	ret
2:	subl %edx, %eax
	ret
3:	andl %edx, %eax
	ret
4:	orl %edx, %eax
	ret
5:	xorl %edx, %eax
	ret

	.section .rodata
rr_aop:	.long 0, 0, 5, 5, 4, 1, 6, 1	# add addu sub subu and or xor nor
imm_aop: .long 0, 0, 7, 7, 4, 1, 6, 0	# addi addiu slti sltiu andi ori xori lui
	.text

# ---- I-type: addi addiu slti sltiu andi ori xori lui
.Limm:
	CLASS 2
	movl %eax, %edi			# opcode
	cmpl $0, o_rt
	je .Lyes
	cmpl $0x0F, %edi
	jne 1f
	CLASS 4
	movl o_uimm, %edx		# lui: a constant
	shll $16, %edx
	movl o_rt, %eax
	call g_const
	jmp .Lyes
1:	cmpl $0x0A, %edi
	je .Lslti0
	cmpl $0x0B, %edi
	je .Lslti
	movl o_imm, %ecx		# operand: simm (add) or uimm (logic)
	cmpl $0x0C, %edi
	jb 2f
	movl o_uimm, %ecx
2:	movl %ecx, o_bval
	movl %edi, %eax
	andl $7, %eax
	movl imm_aop(,%eax,4), %eax
	movl %eax, o_aop
	movl o_rs, %eax
	call g_src
	cmpl $1, %ecx
	jne 3f
	movl %edx, %eax			# constant: fold
	movl o_bval, %edx
	movl o_aop, %ecx
	call fold_alu
	movl %eax, %edx
	movl o_rt, %eax
	call g_const
	jmp .Lyes
3:	movl o_rs, %eax
	cmpl o_rt, %eax
	jne 4f
	call g_read			# in place: one instruction
	movl o_rt, %eax
	call g_write
	movl %eax, %esi
	jmp 6f
4:	testl %ecx, %ecx		# rs in a register, add: lea
	jnz 5f
	cmpl $0, o_aop
	jne 5f
	movl %edx, %eax
	call lock
	pushl %edx
	movl o_rt, %eax
	call g_write
	movl %eax, xr
	popl %eax
	movl %eax, xm
	movl o_bval, %eax
	movl %eax, xa
	movl $0x8D, xo
	call E_RM
	jmp .Lyes
5:	testl %ecx, %ecx
	jnz 7f
	movl %edx, %eax
	call lock
7:	movl o_rt, %eax
	call g_write
	movl %eax, %esi
	movl o_rs, %eax
	call g_src
	movl %esi, %eax
	call mov_desc
6:	cmpl $0, o_bval			# x op 0: nothing more for add/or/xor
	jne 8f
	cmpl $4, o_aop
	jne .Lyes
8:	movl $1, %ecx
	movl o_bval, %edx
	movl %esi, %eax
	call alu_desc
	jmp .Lyes

# fold_alu(eax=a, edx=b, ecx=x86 /n: 0 add 1 or 4 and 6 xor)
fold_alu:
	cmpl $1, %ecx
	jb 1f
	je 2f
	cmpl $4, %ecx
	je 3f
	xorl %edx, %eax
	ret
1:	addl %edx, %eax
	ret
2:	orl %edx, %eax
	ret
3:	andl %edx, %eax
	ret

# ---- slt / sltu / slti / sltiu: cmp, setcc %al, movzbl
.Lslti0:
	CLASS 8
	jmp .Lslti
.Lslt:
	CLASS 8
	cmpl $0, o_rd
	je .Lyes
	movl %eax, %edi			# 0x2A signed, 0x2B unsigned
	movl o_rd, %eax
	movl %eax, o_H
	movl o_rt, %eax
	call g_src
	movl %ecx, o_bkind
	movl %edx, o_bval
	jmp .Lcmpset
.Lslti:
	subl $0x0A-0x2A, %edi		# 0x0A -> 0x2A, 0x0B -> 0x2B
	movl o_rt, %eax
	movl %eax, o_H
	movl $1, o_bkind
	movl o_imm, %eax
	movl %eax, o_bval
.Lcmpset:
	movl o_rs, %eax
	call g_src
	movl %ecx, o_akind
	movl %edx, o_aval
	cmpl $1, %ecx			# both constant: fold
	jne 1f
	cmpl $1, o_bkind
	jne 1f
	xorl %edx, %edx
	movl o_aval, %eax
	cmpl $0x2A, %edi
	jne 2f
	cmpl o_bval, %eax
	setl %dl
	jmp 3f
2:	cmpl o_bval, %eax
	setb %dl
3:	movl o_H, %eax
	call g_const
	jmp .Lyes
1:	cmpl $0, o_akind		# lock the register operands
	jne 4f
	movl o_aval, %eax
	call lock
4:	cmpl $0, o_bkind
	jne 5f
	movl o_bval, %eax
	call lock
5:	movl o_H, %eax			# a source that is also the result:
	cmpl o_rs, %eax			# into its register before g_write
	jne 14f
	call g_read
	call lock
	movl o_H, %eax
14:	cmpl $1, o_bkind
	je 15f
	cmpl o_rt, %eax
	jne 15f
	call g_read
	call lock
15:	movl o_H, %eax			# result register (may evict)
	call g_write
	movl %eax, %esi
	movl o_rs, %eax			# operands again (current locations)
	call g_src
	movl %ecx, o_akind
	movl %edx, o_aval
	testl %ecx, %ecx			# a not in a register: into %eax
	je 6f
	movl $EAX, %eax
	call mov_desc
	movl $0, o_akind
	movl $EAX, o_aval
6:	cmpl $1, o_bkind
	je 7f
	movl o_rt, %eax			# b now: register, memory or constant
	call g_src
	testl %ecx, %ecx
	jne 12f
	movl o_aval, %eax		# both registers: 39 /r cmp r/m(a), r(b)
	movl %eax, xm
	movl %edx, xr
	movl $0x39, xo
	call E_RR
	jmp 8f
12:	cmpl $1, %ecx
	je 13f
	movl %edx, xa			# b in memory: 3B /r cmp r(a), m32
	movl o_aval, %eax
	movl %eax, xr
	movl $0x3B, xo
	call E_RA
	jmp 8f
13:	movl %edx, o_bval
7:	movl o_aval, %eax		# b immediate: 83/81 /7
	movl %eax, xm
	movl $7, xr
	movl o_bval, %eax
	movl %eax, xi
	call E_RI
8:	movl $0x0F9C, xo		# setl / setb %al
	cmpl $0x2A, %edi
	je 9f
	movl $0x0F92, xo
9:	movl $0, xr
	movl $EAX, xm
	call E_RR
	movl $0x0FB6, xo		# movzbl %al, %h
	movl %esi, xr
	movl $EAX, xm
	call E_RR
	jmp .Lyes

# ---- shifts by constant: sll srl sra
.Lsll:
	movl $4, %edi
	jmp .Lshift
.Lsrl:
	movl $5, %edi
	jmp .Lshift
.Lsra:
	movl $7, %edi
.Lshift:
	CLASS 16
	cmpl $0, o_rd
	je .Lyes
	movl o_rt, %eax
	call g_src
	cmpl $1, %ecx
	jne 1f
	movl %edx, %eax			# constant: fold
	movl o_sa, %ecx
	cmpl $4, %edi
	jne 2f
	shll %cl, %eax
	jmp 3f
2:	cmpl $5, %edi
	jne 4f
	shrl %cl, %eax
	jmp 3f
4:	sarl %cl, %eax
3:	movl %eax, %edx
	movl o_rd, %eax
	call g_const
	jmp .Lyes
1:	testl %ecx, %ecx
	jnz 5f
	movl %edx, %eax
	call lock
5:	movl o_rt, %eax
	cmpl o_rd, %eax
	jne 6f
	call g_read
6:	movl o_rd, %eax
	call g_write
	movl %eax, %esi
	call lock
	movl o_rt, %eax
	call g_src
	movl %esi, %eax
	call mov_desc
	cmpl $0, o_sa
	je .Lyes
	movl $0xC1, xo			# C1 /n ib
	movl %edi, xr
	movl %esi, xm
	call E_RR
	movl o_sa, %eax
	OB
	jmp .Lyes

# ---- loads and stores
#   0x20 lb  0x21 lh  0x23 lw  0x24 lbu  0x25 lhu  0x28 sb  0x29 sh  0x2B sw
.Llwc1:					# lwc1 ft, off(base)
	CLASS 32
	call cu1_check
	movl fv+K_FT*4, %eax
	movl %eax, o_fpd
	.ifndef NO_FPC
	.ifndef FPC_NOLD
	call fp_lazy_ld			# direct address: remembered, not loaded
	jnc .Lyes
	.endif
	.endif
	movl $0x23, %eax		# as lw (then the cached copy is dropped)
	jmp .Lmem
.Lswc1:					# swc1 ft, off(base)
	CLASS 64
	call cu1_check
	movl fv+K_FT*4, %eax
	movl %eax, o_fpv
	.ifndef NO_FPC
	call lz_spill			# (a store may alias a remembered load)
	movl o_fpv, %eax
	call lz_find			# a remembered load stored again: as memory
	testl %eax, %eax
	js 2f
	call lz_mat
2:	movl o_fpv, %eax
	call fp_find
	testl %eax, %eax
	js 1f
	call fp_direct			# cached value to a direct address
	jnc .Lfpst
	movl o_fpv, %eax		# else: write it back, store from memory
	call fp_store_entry
1:
	.endif
	movl $0x2B, %eax		# as sw
	jmp .Lmem

.Lfpld:					# flds off(base)
	call fp_begin
	call fp_room
	movl $0xD9, xo
	movl $0, xr
	movl o_B, %eax
	movl %eax, xm
	movl o_imm, %eax
	movl %eax, xa
	call E_RM
	movl o_fpd, %eax
	call fp_push
	jmp .Lyes
.Lfpst:					# fsts off(base) from the top
	movl o_fpv, %eax
	call fp_find
	call fp_totop
	movl $0xD9, xo
	movl $2, xr
	movl o_B, %eax
	movl %eax, xm
	movl o_imm, %eax
	movl %eax, xa
	call E_RM
	jmp .Lyes

# fp_direct -> CF clear, o_B set, if the access (o_rs, o_imm) is a direct
# host address: base $sp, or a base checked at block start
fp_direct:
	cmpl $29, o_rs
	je 1f
	call guarded
	jnc 8f
	movl o_rs, %eax
	call g_read
	movl %eax, o_B
	call lock
	clc
	ret
1:	movl $ESP, o_B
	clc
	ret
8:	stc
	ret

.Lcop1:					# mfc1 / mtc1 / add.s sub.s mul.s div.s
	CLASS 1
	cmpl $0, o_rs
	je 1f
	.ifndef NO_FPC
	.ifndef FPC_NOOP
	cmpl $16, o_rs
	je .Lfpop
	cmpl $20, o_rs			# cvt.s.w
	je .Lfpcvtsw
	.endif
	.endif
	cmpl $4, o_rs
	jne .Lno
	call cu1_check			# mtc1 rt, fs
	movl fv+K_FS*4, %eax		# (a cached copy is stale now)
	call fp_drop
	movl fv+K_FS*4, %eax
	call lz_forget
	movl o_rt, %eax
	call g_src
	cmpl $1, %ecx
	je 2f
	cmpl $2, %ecx
	jne 3f
	movl $EAX, %eax
	call mov_desc
	movl $EAX, %edx
3:	movl %edx, xr			# movl %r, FS
	movl fv+K_FS*4, %eax
	movl %eax, xa
	movl $0x89, xo
	call E_RA
	jmp .Lyes
2:	pushl %edx			# movl $imm, FS
	movl $0xC7, xo
	movl $0, xr
	movl fv+K_FS*4, %eax
	movl %eax, xa
	call E_RA
	popl %eax
	OD
	jmp .Lyes
1:	call cu1_check			# mfc1 rt, fs
	movl fv+K_FS*4, %eax		# a cached value goes to memory first
	call fp_store_entry
	movl fv+K_FS*4, %eax
	call lz_find
	testl %eax, %eax
	js 3f
	call lz_mat
3:
	cmpl $0, o_rt
	je .Lyes
	movl o_rt, %eax
	call g_write
	movl %eax, xr
	movl fv+K_FS*4, %eax
	movl %eax, xa
	movl $0x8B, xo
	call E_RA
	jmp .Lyes

# ---- daddu rd, rs, $0 / rd, $0, rt: a 64-bit move.  The low word goes
# through the cache; the stored high word and its tag are copied as they
# are (the tag compares with the same low word), which reads exactly as
# the template's canonical result.
.Ldaddu:
	CLASS 1
	movl o_rs, %edi			# source
	cmpl $0, o_rt
	je 1f
	cmpl $0, o_rs
	jne .Lno
	movl o_rt, %edi
1:	cmpl $0, o_rd
	je .Lyes
	cmpl o_rd, %edi
	je .Lyes			# move to itself
	movl %edi, %eax
	call g_src
	testl %ecx, %ecx
	jnz 2f
	movl %edx, %eax
	call lock
2:	movl o_rd, %eax
	call g_write
	movl %eax, %esi
	movl %edi, %eax
	call g_src
	movl %esi, %eax
	call mov_desc
	movl $EAX, xr			# high word, tag: memory to memory
	leal gpr+4(,%edi,8), %eax
	movl %eax, xa
	movl $0x8B, xo
	call E_RA
	movl o_rd, %eax
	leal gpr+4(,%eax,8), %eax
	movl %eax, xa
	movl $0x89, xo
	call E_RA
	leal gpr_tag(,%edi,4), %eax
	movl %eax, xa
	movl $0x8B, xo
	call E_RA
	movl o_rd, %eax
	leal gpr_tag(,%eax,4), %eax
	movl %eax, xa
	movl $0x89, xo
	call E_RA
	jmp .Lyes

.Lld:					# ld rt, off(base): $sp or a checked base
	CLASS 32
	movl o_rt, %eax			# (not into its own base: two loads from it)
	cmpl o_rs, %eax
	je .Lno
	call ld_base
	jc .Lno
	cmpl $0, o_rt
	je .Lyes
	movl o_rt, %eax			# low word (guest word at +4) -> cache
	call g_write
	movl %eax, %esi
	movl %eax, xr
	movl $0x8B, xo
	movl o_B, %eax
	movl %eax, xm
	movl o_imm, %eax
	addl $4, %eax
	movl %eax, xa
	call E_RM
	movl $EAX, xr			# high word -> gpr hi
	movl o_imm, %eax
	movl %eax, xa
	call E_RM
	movl o_rt, %eax
	leal gpr+4(,%eax,8), %eax
	movl %eax, xa
	movl $0x89, xo
	call E_RA
	movl %esi, xr			# tag = low word
	movl o_rt, %eax
	leal gpr_tag(,%eax,4), %eax
	movl %eax, xa
	call E_RA
	jmp .Lyes

.Lsd:					# sd rt, off(base): high = tag == low ? hi : sext
	CLASS 64
	call lz_spill
	call ld_base
	jc .Lno
	cmpl $0, o_rt
	jne 1f
	movl $0xC7, xo			# $zero: two zero words
	movl $0, xr
	movl o_B, %eax
	movl %eax, xm
	movl o_imm, %eax
	movl %eax, xa
	call E_RM
	xorl %eax, %eax
	OD
	addl $4, xa
	call E_RM
	xorl %eax, %eax
	OD
	jmp .Lyes
1:	movl o_rt, %eax
	call g_read
	movl %eax, %esi
	movl $0x89, xo			# movl %r, %eax ; sarl $31, %eax
	movl %esi, xr
	movl $EAX, xm
	call E_RR
	movl $0xC1, xo
	movl $7, xr
	call E_RR
	movl $31, %eax
	OB
	movl $0x3B, xo			# cmpl gpr_tag[rt], %r
	movl %esi, xr
	movl o_rt, %eax
	leal gpr_tag(,%eax,4), %eax
	movl %eax, xa
	call E_RA
	movl $0x75, xo			# jne +6 ; movl gpr hi[rt], %eax (P5: no cmov)
	call e_op
	movl $6, %eax
	OB
	movl $0x8B, xo
	movl $EAX, xr
	movl o_rt, %eax
	leal gpr+4(,%eax,8), %eax
	movl %eax, xa
	call E_RA
	movl $0x89, xo			# movl %eax, off(base) ; movl %r, off+4(base)
	movl o_B, %eax
	movl %eax, xm
	movl o_imm, %eax
	movl %eax, xa
	call E_RM
	movl %esi, xr
	addl $4, xa
	call E_RM
	jmp .Lyes

# ld_base -> CF clear and o_B = host register of the base if ld/sd can be
# direct: base $sp, or a base checked at block start covering both words
ld_base:
	movl o_rs, %eax
	cmpl $29, %eax
	je 1f
	call guarded
	jnc 8f
	movl o_rs, %eax
	movl o_imm, %edx
	addl $4, %edx
	cmpl gmax(,%eax,4), %edx
	jg 8f
	call g_read
	movl %eax, o_B
	call lock
	clc
	ret
1:	movl $ESP, o_B
	clc
	ret
8:	stc
	ret

.Lmem:
	movl %eax, %edi
	movl %edi, %ecx
	subl $0x20, %ecx
	movl mem_kind(,%ecx,4), %ecx
	testl %ecx, %ecx
	jz .Lno
	movl %ecx, o_kind		# 1..5 loads w h hu b bu, 6..8 stores w h b
	cmpl $6, %ecx
	jae .Lstore
	CLASS 32
	cmpl $0, o_fpd
	jne .Lload_go
	cmpl $0, o_rt			# load into $zero: nothing (as the templates)
	je .Lyes
.Lload_go:
	cmpl $29, o_rs
	je .Lload_sp
	movl o_rs, %eax
	call g_src
	cmpl $1, %ecx
	je .Lload_abs
	call guarded
	jc .Lload_guarded
	testl %ecx, %ecx
	jnz 1f
	movl %edx, %eax
	call lock
1:	movl o_rs, %eax			# base into a register
	call g_read
	movl %eax, o_B
	call lock
	call ld_dest			# destination
	movl %eax, o_H
	movl $0x8D, xo			# leal (off - KSEG0)(base), %eax
	movl $EAX, xr
	movl o_B, %eax
	movl %eax, xm
	movl o_imm, %eax
	subl $KSEG0, %eax
	movl %eax, xa
	call E_RM
	movl $EAX, xm			# cmpl $rdram_eff, %eax
	movl $7, xr
	movl rdram_eff, %eax
	movl %eax, xi
	call E_RI
	movl $3, %eax			# jae slow (cold)
	call jcc32
	movl %eax, o_P1
	movl o_kind, %ecx		# byte / halfword: word-native address
	movl load_xor(,%ecx,4), %eax
	testl %eax, %eax
	jz 3f
	movl %eax, xi
	movl $6, xr
	movl $EAX, xm
	call E_RI
3:	movl o_kind, %ecx		# mov* KSEG0(%eax), %h
	movl load_op(,%ecx,4), %eax
	movl %eax, xo
	movl o_H, %eax
	movl %eax, xr
	movl $EAX, xm
	movl $KSEG0, xa
	call E_RM
	call cold_begin			# ---- slow path
	movl o_H, %eax			# the destination's old value is dead
	cmpl o_B, %eax			# (unless it is the base)
	je 16f
	movl %eax, o_skip
16:	call opt_sync
	movl $-1, o_skip
	movl $0x8D, xo			# leal off(base), %eax
	movl $EAX, xr
	movl o_B, %eax
	movl %eax, xm
	movl o_imm, %eax
	movl %eax, xa
	call E_RM
	movl $ECX, %eax
	movl c_epc, %edx
	call mov_ri
	movl o_kind, %ecx
	movl load_helper(,%ecx,4), %eax
	call call32
	call fp_restore
	movl o_kind, %ecx		# extend like the templates
	movl load_ext(,%ecx,4), %eax
	testl %eax, %eax
	jz 2f
	movl %eax, xo
	movl $EAX, xr
	movl $EAX, xm
	call E_RR
2:	call reload_ecx
	movl $EAX, %ecx			# result to its register
	movl o_H, %eax
	movl $0, %ecx
	movl $EAX, %edx
	call mov_desc
	call cold_end
	jmp .Lload_done

.Lload_guarded:			# base checked at block start: direct
	movl o_rs, %eax
	call g_read
	movl %eax, o_B
	call lock
	call ld_dest
	movl %eax, xr
	movl o_kind, %ecx
	cmpl $1, %ecx
	jne 1f
	movl $0x8B, xo			# movl off(base), %h
	movl o_B, %eax
	movl %eax, xm
	movl o_imm, %eax
	movl %eax, xa
	call E_RM
	jmp .Lload_done
1:	pushl xr			# leal off(base), %eax ; xorl $3/$2 ; mov*x (%eax)
	movl $0x8D, xo
	movl $EAX, xr
	movl o_B, %eax
	movl %eax, xm
	movl o_imm, %eax
	movl %eax, xa
	call E_RM
	movl o_kind, %ecx
	movl load_xor(,%ecx,4), %eax
	movl %eax, xi
	movl $6, xr
	movl $EAX, xm
	call E_RI
	popl xr
	movl o_kind, %ecx
	movl load_op(,%ecx,4), %eax
	movl %eax, xo
	movl $EAX, xm
	movl $0, xa
	call E_RM
	jmp .Lload_done

.Lstore_guarded:
	movl o_rs, %eax
	call g_read
	movl %eax, o_B
	call lock
	call v_src
	testl %ecx, %ecx
	jnz 1f
	movl %edx, %eax
	call lock
1:	call st_fast
	jmp .Lyes

.Lload_sp:				# base $sp: one host load
	call ld_dest
	movl %eax, xr
	movl o_kind, %ecx
	movl load_op(,%ecx,4), %eax
	movl %eax, xo
	movl $ESP, xm
	movl o_imm, %eax
	xorl load_xor(,%ecx,4), %eax
	movl %eax, xa
	call E_RM
	jmp .Lload_done

.Lload_abs:				# constant address in KSEG0 RDRAM
	addl o_imm, %edx
	leal -KSEG0(%edx), %eax
	cmpl rdram_eff, %eax
	jae .Lmem_flush
	movl o_kind, %ecx
	testl load_align(,%ecx,4), %edx
	jnz .Lmem_flush
	xorl load_xor(,%ecx,4), %edx
	pushl %edx
	call ld_dest
	movl %eax, xr
	popl %eax
	movl %eax, xa
	movl o_kind, %ecx
	movl load_op(,%ecx,4), %eax
	movl %eax, xo
	call E_RA			# mov abs, %h (also movzx/movsx)
.Lload_done:
	cmpl $0, o_fpd			# lwc1: %eax -> the FPR
	je .Lyes
	movl $EAX, xr
	movl o_fpd, %eax
	movl %eax, xa
	movl $0x89, xo
	call E_RA
	movl o_fpd, %eax		# a cached copy is stale now
	call fp_drop
	movl o_fpd, %eax
	call lz_forget
	jmp .Lyes

.Lmem_flush:				# leave it to the template
	jmp .Lno

.Lstore:
	CLASS 64
	call lz_spill
	cmpl $29, o_rs
	je .Lstore_sp
	movl o_rs, %eax
	call g_src
	cmpl $1, %ecx
	je .Lstore_abs
	call guarded
	jc .Lstore_guarded
	testl %ecx, %ecx
	jnz 1f
	movl %edx, %eax
	call lock
1:	movl o_rs, %eax
	call g_read
	movl %eax, o_B
	call lock
	call v_src			# value operand
	testl %ecx, %ecx
	jnz 2f
	movl %edx, %eax
	call lock
2:	movl $0x8D, xo			# leal off(base), %edx
	movl $EDX, xr
	movl o_B, %eax
	movl %eax, xm
	movl o_imm, %eax
	movl %eax, xa
	call E_RM
	movl $0xC1, xo			# shrl $12, %edx
	movl $5, xr
	movl $EDX, xm
	call E_RR
	movl $12, %eax
	OB
	movl $0x83, xo			# cmpl $0, vtlb_w(,%edx,4)
	call e_op
	movl $0x3C, %eax		# ModRM 00 /7 100 ; SIB 10 010 101
	OB
	movl $0x95, %eax
	OB
	movl $vtlb_w, %eax
	OD
	xorl %eax, %eax
	OB
	movl $5, %eax			# jne slow (cold)
	call jcc32
	movl %eax, o_P1
	call st_fast
	call cold_begin			# ---- slow path
	call opt_sync
	call v_src			# value -> %edx
	movl $EDX, %eax
	call mov_desc
	movl $0x8D, xo			# leal off(base), %eax
	movl $EAX, xr
	movl o_B, %eax
	movl %eax, xm
	movl o_imm, %eax
	movl %eax, xa
	call E_RM
	movl $ECX, %eax
	movl c_epc, %edx
	call mov_ri
	movl o_kind, %ecx
	movl store_helper-24(,%ecx,4), %eax
	call call32
	call fp_restore
	call reload_ecx
	call cold_end
	jmp .Lyes

# v_src -> ecx/edx: the stored value (guest rt, or the FPR of swc1)
v_src:
	movl o_fpv, %edx
	testl %edx, %edx
	jz 1f
	movl $2, %ecx
	ret
1:	movl o_rt, %eax
	jmp g_src

# ld_dest -> eax = host register a load writes (%eax for lwc1)
ld_dest:
	cmpl $0, o_fpd
	jne 1f
	movl o_rt, %eax
	jmp g_write
1:	movl $EAX, %eax
	ret

# cu1_check -- before the block's first COP1-class instruction: Status.CU1
# clear raises Coprocessor Unusable (cold path; libultra's lazy FPU save)
	.globl cu1_check
cu1_check:
	cmpl $0, c_cu1
	jne 9f
	movl $1, c_cu1
	movl $0xF7, xo			# testl $0x20000000, Status
	movl $0, xr
	movl $cop0+12*4, xa
	call E_RA
	movl $0x20000000, %eax
	OD
	movl $4, %eax			# jz cold
	call jcc32
	pushl %eax
	call cold_on
	popl %eax
	call patch_here
	call opt_sync
	movl $EDX, %eax
	movl c_epc, %edx
	call mov_ri
	movl $th_op_cop1_unusable, %eax
	call call32
	call cold_off
9:	ret

# st_fast -- the direct store of the general case: word to off(base);
# byte / halfword through %edx = (base + off) ^ 3 / ^ 2
st_fast:
	cmpl $6, o_kind
	jne 1f
	call v_src
	cmpl $1, %ecx
	je 2f
	cmpl $2, %ecx
	jne 3f
	movl $EAX, %eax			# value in memory: through %eax
	call mov_desc
	movl $EAX, %edx
3:	movl %edx, xr			# movl %r, off(base)
	movl $0x89, xo
	movl o_B, %eax
	movl %eax, xm
	movl o_imm, %eax
	movl %eax, xa
	jmp E_RM
2:	pushl %edx			# movl $imm, off(base)
	movl $0, xr
	movl $0xC7, xo
	movl o_B, %eax
	movl %eax, xm
	movl o_imm, %eax
	movl %eax, xa
	call E_RM
	popl %eax
	OD
	ret
1:	movl $0x8D, xo			# leal off(base), %edx ; xorl $3, %edx
	movl $EDX, xr
	movl o_B, %eax
	movl %eax, xm
	movl o_imm, %eax
	movl %eax, xa
	call E_RM
	movl $6, xr
	movl $EDX, xm
	movl $3, xi
	cmpl $8, o_kind
	je 4f
	movl $2, xi
4:	call E_RI
	call v_src			# value: a byte register or %eax
	testl %ecx, %ecx
	jne 5f
	cmpl $8, o_kind
	jne 6f
	cmpl $EBX, %edx
	jbe 6f
5:	movl $EAX, %eax
	call mov_desc
	movl $EAX, %edx
6:	movl %edx, xr			# movb %rl, (%edx) / movw %r, (%edx)
	movl $EDX, xm
	movl $0, xa
	movl $0x88, xo
	cmpl $8, o_kind
	je E_RM
	movl $0x89, xo
	movl $0x66, %eax		# operand-size prefix
	OB
	jmp E_RM

.Lstore_sp:				# base $sp: one host store (no code there)
	call v_src
	cmpl $2, %ecx
	je 1f
	testl %ecx, %ecx
	jne 2f
	cmpl $8, o_kind
	jne 3f
	cmpl $EBX, %edx			# byte store needs al/cl/dl/bl
	jbe 3f
1:	movl $EAX, %eax
	call mov_desc
	movl $EAX, %edx
3:	movl %edx, xr
	movl $ESP, xm
	call st_sp_op
	call E_RM
	jmp .Lyes
2:	pushl %edx			# immediate
	movl $0, xr
	movl $ESP, xm
	call st_sp_op
	addl $0x3E, xo			# 88/89 -> C6/C7
	call E_RM
	popl %eax
	cmpl $6, o_kind
	je 4f
	cmpl $7, o_kind
	je 5f
	OB
	jmp .Lyes
4:	call od
	jmp .Lyes
5:	pushl %eax
	OB
	popl %eax
	shrl $8, %eax
	OB
	jmp .Lyes

# st_sp_op -- xo / xa for a store at off($sp) (prefix for halfwords)
st_sp_op:
	movl o_imm, %eax
	movl $0x89, xo
	cmpl $6, o_kind
	je 1f
	cmpl $8, o_kind
	je 2f
	xorl $2, %eax
	pushl %eax
	movl $0x66, %eax
	OB
	popl %eax
	jmp 1f
2:	xorl $3, %eax
	movl $0x88, xo
1:	movl %eax, xa
	ret

.Lstore_abs:				# constant address: one page-table test
	addl o_imm, %edx
	leal -KSEG0(%edx), %eax
	cmpl rdram_eff, %eax
	jae .Lmem_flush
	movl o_kind, %ecx
	testl store_align-24(,%ecx,4), %edx
	jnz .Lmem_flush
	movl %edx, o_aval		# guest address
	call v_src			# value in a register (byte: al..bl)
	testl %ecx, %ecx
	jne 1f
	cmpl $8, o_kind
	jne 2f
	cmpl $EBX, %edx
	jbe 2f
1:	cmpl $0, o_fpv
	jne 3f
	movl o_rt, %eax
	testl %eax, %eax
	jz 3f
	call g_read
	movl %eax, %edx
	cmpl $8, o_kind
	jne 2f
	cmpl $EBX, %edx
	jbe 2f
3:	call v_src			# via %eax
	movl $EAX, %eax
	call mov_desc
	movl $EAX, %edx
2:	movl %edx, o_bval		# value register
	movl %edx, %eax
	call lock
	movl $0xF6, xo			# testb $1, vtlb_w[page]
	movl $0, xr
	movl o_aval, %eax
	shrl $12, %eax
	leal vtlb_w(,%eax,4), %eax
	movl %eax, xa
	call E_RA
	movl $1, %eax
	OB
	movl $5, %eax			# jnz slow (cold)
	call jcc32
	movl %eax, o_P1
	movl o_bval, %eax		# store
	movl %eax, xr
	movl o_aval, %eax
	movl o_kind, %ecx
	movl $0x89, xo
	cmpl $6, %ecx
	je 4f
	cmpl $7, %ecx
	je 5f
	xorl $3, %eax
	movl $0x88, xo
	jmp 4f
5:	xorl $2, %eax
	pushl %eax
	movl $0x66, %eax
	OB
	popl %eax
4:	movl %eax, xa
	call E_RA
	call cold_begin			# ---- slow path
	call opt_sync
	xorl %ecx, %ecx			# value -> %edx
	movl o_bval, %edx
	movl $EDX, %eax
	call mov_desc
	movl $EAX, %eax
	movl o_aval, %edx
	call mov_ri
	movl $ECX, %eax
	movl c_epc, %edx
	call mov_ri
	movl o_kind, %ecx
	movl store_helper-24(,%ecx,4), %eax
	call call32
	call fp_restore
	call reload_ecx
	call cold_end
	jmp .Lyes

	.section .rodata
# by opcode - 0x20: kind 1 lw 2 lh 3 lhu 4 lb 5 lbu 6 sw 7 sh 8 sb
mem_kind:	.long 4, 2, 0, 1, 5, 3, 0, 0, 8, 7, 0, 6, 0, 0, 0, 0
load_op:	.long 0, 0x8B, 0x0FBF, 0x0FB7, 0x0FBE, 0x0FB6
load_xor:	.long 0, 0, 2, 2, 3, 3
load_align:	.long 0, 3, 1, 1, 0, 0
load_ext:	.long 0, 0, 0x0FBF, 0x0FB7, 0x0FBE, 0x0FB6
load_helper:	.long 0, th_mem_r32, th_mem_r16, th_mem_r16, th_mem_r8, th_mem_r8
store_helper:	.long th_mem_w32, th_mem_w16, th_mem_w8
store_align:	.long 3, 1, 0
	.text

# ------------------------------------------------------------------ cold code
# Paths that almost never run (slice-end yields) go to a separate area, so
# the hot path of a block can fall straight into the next block.

	.set COLD_SIZE,		0x01000000
	.section .jit, "awx", @nobits
	.balign 64
	.globl jitc
jitc:		.space COLD_SIZE
	.globl jitc_end
jitc_end:
	.bss
	.globl cold_ptr
cold_ptr:	.space 4
main_save:	.space 4
host_save:	.space 20
	.text

# opt_cold_reset -- empty the cold area (code cache flush)
	.globl opt_cold_reset
opt_cold_reset:
	movl $jitc, cold_ptr
	ret

# cold_on / cold_off -- emit into the cold area (not counted as fast path)
cold_on:
	cmpl $0, cold_ptr
	jne 1f
	movl $jitc, cold_ptr
1:	movl jit_ptr, %eax
	movl %eax, main_save
	movl cold_ptr, %eax
	movl %eax, jit_ptr
	movl c_host, %eax
	movl %eax, host_save
	movl c_cat, %eax
	movl %eax, host_save+4
	movl c_cat+4, %eax
	movl %eax, host_save+8
	movl c_cat+8, %eax
	movl %eax, host_save+12
	movl c_cat+12, %eax
	movl %eax, host_save+16
	movl $1, in_stub
	ret
cold_off:
	movl jit_ptr, %eax
	movl %eax, cold_ptr
	movl main_save, %eax
	movl %eax, jit_ptr
	movl host_save, %eax
	movl %eax, c_host
	movl host_save+4, %eax
	movl %eax, c_cat
	movl host_save+8, %eax
	movl %eax, c_cat+4
	movl host_save+12, %eax
	movl %eax, c_cat+8
	movl host_save+16, %eax
	movl %eax, c_cat+12
	movl $0, in_stub
	ret

# exit_pc(eax=guest pc) -- leave compiled code for the dispatcher at pc
# (the register cache is written back already)
exit_pc:
	pushl %eax
	call store_homes
	popl %eax
	movl %eax, fv+K_ARG0*4
	movl $tpl_X_PCEXIT, %eax
	jmp emit_tpl

# ------------------------------------------------------------------ edges

# prof_begin -- profile builds: incl of a record counter, patched by
# prof_end(eax = host instructions still to come on this path)
	.bss
prof_pos:	.space 4
	.text
prof_begin:
	.ifdef PROFILE
	pushl in_stub
	movl $1, in_stub
	movl $0xFF, xo			# incl abs (address patched later)
	movl $0, xr
	movl $0, xa
	call E_RA
	popl in_stub
	movl jit_ptr, %eax
	subl $4, %eax
	movl %eax, prof_pos
	.endif
	ret
prof_end:
	.ifdef PROFILE
	HPUSH
	addl %eax, c_host
	addl %eax, c_cat+8
	movl c_n, %eax
	movl %eax, fv+K_CYC*4
	call prof_new
	HPOP
	movl prof_pos, %edx
	movl %eax, (%edx)
	.endif
	ret

# charge -- subl $c_n, cyc_left
charge:
	movl $5, xr
	movl $cyc_left, xa
	movl c_n, %eax
	movl %eax, xi
	jmp E_AI

# jmp_label(eax=leader index) -- jmp to a unit label (fixed up at the end)
jmp_label:
	pushl %eax
	call jmp32
	jmp 1f
# jcc_label(eax=cc, edx=leader index)
jcc_label:
	pushl %edx
	call jcc32
1:	movl $-4, (%eax)		# rel32 = target - P - 4 after fixup
	pushl %edi
	movl %eax, %edi
	movl 4(%esp), %eax
	call fixup_add
	popl %edi
	addl $4, %esp
	ret

# opt_goto(eax=leader index, edx=its vaddr) -- internal edge after the
# block's last instruction: charge, yield at the slice end, else jump
	.globl opt_goto
opt_goto:
	movl $2, o_cat
	call opt_goto_
	movl $3, o_cat
	ret
opt_goto_:
	pushl %ebx
	pushl %esi
	movl %eax, %ebx
	movl %edx, %esi
	movl o_liveout, %eax
	movl %eax, o_fmask
	movl o_fliveout, %eax
	movl %eax, o_ffmask
	call opt_flush_local
	movl $-2, o_fmask
	movl $-1, o_ffmask
	.ifndef EXACT_TIME		# forward edge: charge only, no slice check
	cmpl cur, %ebx			# (backward edges and unit exits still check)
	jbe 2f
	call prof_begin
	call charge
	cmpl $0, opt_fb
	jne 3f
	movl cur, %eax
	incl %eax
	cmpl %eax, %ebx
	je 4f				# the next block: fall through
3:	movl %ebx, %eax
	call jmp_label
4:	xorl %eax, %eax
	call prof_end
	jmp 9f
2:
	.endif
	cmpl $0, opt_fb			# (a fallback copy is not followed by its next)
	jne 1f
	movl cur, %eax			# next block: fall through
	incl %eax
	cmpl %eax, %ebx
	jne 1f
	call prof_begin
	call charge
	movl $0xE, %eax			# jle cold
	call jcc32
	pushl %eax
	xorl %eax, %eax
	call prof_end
	call cold_on
	movl (%esp), %eax
	call patch_here
	movl %esi, %eax
	call exit_pc
	call cold_off
	addl $4, %esp
	jmp 9f
1:	call prof_begin
	call charge
	movl $0xF, %eax
	movl %ebx, %edx
	call jcc_label
	xorl %eax, %eax
	call prof_end
	movl $1, in_stub		# slice over: inline exit (never falls on)
	HPUSH
	movl %esi, %eax
	call exit_pc
	HPOP
	movl $0, in_stub
9:	popl %esi
	popl %ebx
	ret

# ------------------------------------------------------------------ branches

# insn_dest(eax=insn) -> eax = GPR it may write (0: none); conservative
	.globl insn_dest
insn_dest:
	movl %eax, %edx
	shrl $26, %edx
	jz 1f
	cmpl $1, %edx			# REGIMM: link forms
	je 2f
	cmpl $3, %edx
	je 2f
	movl %edx, %ecx
	subl $0x02, %ecx		# j, beq.. (2..7), likely (0x14..0x17)
	cmpl $6, %ecx
	jb 3f
	cmpl $0x14, %edx
	jb 4f
	cmpl $0x17, %edx
	jbe 3f
	cmpl $0x28, %edx		# stores except sc
	jb 4f
	cmpl $0x2F, %edx
	jbe 3f
	cmpl $0x39, %edx
	je 3f
	cmpl $0x3D, %edx
	je 3f
	cmpl $0x3F, %edx
	je 3f
4:	shrl $16, %eax			# rt
	andl $31, %eax
	ret
1:	shrl $11, %eax			# rd
	andl $31, %eax
	ret
2:	movl $31, %eax
	ret
3:	xorl %eax, %eax
	ret

	.bss
	.globl br_cc, br_a, br_b
br_cc:		.space 4		# x86 condition code of "taken"
br_a:		.space 4		# operands: guest registers (b = 0 for zero-compares)
br_b:		.space 4
	.text

# br_kind_of(eax=insn) -> eax = x86 cc of the taken condition, 0 if not a
# plain compare branch (beq bne blez bgtz bltz bgez and their likely forms);
# br_a / br_b set
	.globl br_kind_of
br_kind_of:
	movl %eax, %edx			# bc1f / bc1t (+ likely): the FCR31 condition
	andl $0xFFE20000, %edx
	cmpl $0x45000000, %edx
	jne 8f
	.ifndef FPC_NOBC
	movl $32, br_a			# (operand "32": the condition bit)
	movl $0, br_b
	testl $0x00010000, %eax
	movl $4, %eax			# bc1f: taken if clear (je); bc1t: jne
	jz 7f
	movl $5, %eax
7:	ret
	.else
	xorl %eax, %eax
	ret
	.endif
8:	movl %eax, %edx
	shrl $21, %edx
	andl $31, %edx
	movl %edx, br_a
	movl %eax, %edx
	shrl $16, %edx
	andl $31, %edx
	movl %edx, br_b
	movl %eax, %ecx
	shrl $26, %ecx
	cmpl $1, %ecx
	je 1f
	andl $~0x10, %ecx		# likely forms 0x14..0x17 -> 0x04..0x07
	subl $4, %ecx
	cmpl $4, %ecx
	jae 9f
	cmpl $2, %ecx
	jb 2f
	movl $0, br_b			# blez / bgtz: against zero
2:	movl br_cc_pri(,%ecx,4), %eax
	ret
1:	cmpl $3, %edx			# REGIMM rt 0..3: bltz bgez bltzl bgezl
	ja 9f
	andl $1, %edx
	movl $0, br_b
	movl br_cc_rim(,%edx,4), %eax
	ret
9:	xorl %eax, %eax
	ret
	.section .rodata
br_cc_pri:	.long 0x4, 0x5, 0xE, 0xF	# je jne jle jg
br_cc_rim:	.long 0xC, 0xD			# jl jge
	.text

# br_cmp -- emit the compare of br_a with br_b (cache flushed) and leave the
# x86 condition in br_cc (the swap keeps beq/bne valid); eax = 0, or 1
# (nothing emitted) if both are constants
br_cmp:
	cmpl $32, br_a			# bc1: testl $0x800000, fcr31
	jne 1f
	movl $0xF7, xo
	movl $0, xr
	movl $fcr31, xa
	call E_RA
	movl $0x00800000, %eax
	OD
	xorl %eax, %eax
	ret
1:	pushl %ebx
	movl br_a, %eax
	call g_src
	movl %ecx, o_akind
	movl %edx, o_aval
	movl br_b, %eax
	call g_src
	movl %ecx, o_bkind
	movl %edx, o_bval
	cmpl $1, o_akind
	jne 3f
	cmpl $1, %ecx
	jne 2f
	movl $1, %eax			# both constant: the caller decides
	popl %ebx
	ret
2:	movl o_aval, %eax		# a constant only (beq/bne): swap
	xchgl %eax, o_bval
	movl %eax, o_aval
	movl o_akind, %eax
	xchgl %eax, o_bkind
	movl %eax, o_akind
3:	cmpl $0, o_akind		# a in memory, b not an immediate: a -> %eax
	je 4f
	cmpl $1, o_bkind
	je 4f
	movl $EAX, %eax
	movl o_akind, %ecx
	movl o_aval, %edx
	call mov_desc
	movl $0, o_akind
	movl $EAX, o_aval
4:	cmpl $1, o_bkind
	jne 5f
	movl $7, xr			# cmp a, $imm (83/81 /7)
	movl o_bval, %eax
	movl %eax, xi
	movl o_aval, %eax
	cmpl $0, o_akind
	jne 6f
	movl %eax, xm
	call E_RI
	jmp 8f
6:	movl %eax, xa
	call E_AI
	jmp 8f
5:	movl o_aval, %eax		# a register: cmp r(a), r/m(b)
	movl %eax, xr
	movl o_bval, %eax
	cmpl $0, o_bkind
	jne 7f
	movl %eax, xm
	movl $0x3B, xo
	call E_RR
	jmp 8f
7:	movl %eax, xa
	movl $0x3B, xo
	call E_RA
8:	xorl %eax, %eax
	popl %ebx
	ret


# opt_brcode(eax = leader index of "taken", edx = of "not taken", ecx =
# taken pc, ebx = not-taken pc) -- after the delay slot of a plain compare
# branch (br_a, br_b, br_cc set; cache flushed; operands not both constant):
# charge once, yield to the dispatcher at the slice end (cold), else compare
# and jump; falls into the next block when that is the not-taken one
	.globl opt_brcode
	.bss
ob_t:	.space 4
ob_n:	.space 4
ob_tpc:	.space 4
ob_npc:	.space 4
	.text
opt_brcode:
	movl $2, o_cat
	call opt_brcode_
	movl $3, o_cat
	ret
opt_brcode_:
	movl %eax, ob_t
	movl %edx, ob_n
	movl %ecx, ob_tpc
	movl %ebx, ob_npc
	call prof_begin
	call charge
	.ifndef EXACT_TIME		# both targets forward: no slice check
	movl cur, %eax
	cmpl %eax, ob_t
	jbe 5f
	cmpl %eax, ob_n
	ja 6f
5:
	.endif
	movl $0xE, %eax			# jle cold: compare there and exit
	call jcc32
	pushl %eax
	call cold_on
	movl (%esp), %eax
	call patch_here
	call br_cmp
	movl br_cc, %eax
	call jcc32
	pushl %eax
	movl ob_npc, %eax
	call exit_pc
	popl %eax
	call patch_here
	movl ob_tpc, %eax
	call exit_pc
	call cold_off
	addl $4, %esp
6:	call br_cmp			# hot: compare, jump
	movl br_cc, %eax
	movl ob_t, %edx
	call jcc_label
	movl cur, %eax
	incl %eax
	cmpl $0, opt_fb
	jne 2f
	cmpl ob_n, %eax
	je 1f
2:	movl ob_n, %eax
	call jmp_label
1:	xorl %eax, %eax
	jmp prof_end

# opt_brl_test -- branch likely: compare and jump to the returned rel32
# (eax, patch with patch_here) when NOT taken
	.globl opt_brl_test
opt_brl_test:
	movl $2, o_cat
	call opt_brl_test_
	movl $3, o_cat
	ret
opt_brl_test_:
	call br_cmp
	movl br_cc, %eax
	xorl $1, %eax
	jmp jcc32
	.globl patch_here

# opt_entry(eax=block vaddr, edx=body) -> eax = entry for blk_tab: in the
# cold area, the header word (vaddr, checked by every lookup) and a jmp to
# the body.  Profile builds count it as one host instruction, no guest ones.
	.globl opt_entry
opt_entry:
	pushl %ebx
	pushl %esi
	movl %edx, %esi
	movl %eax, %ebx
	call cold_on
	movl %ebx, %eax			# header
	OD
	movl jit_ptr, %ebx		# entry
	.ifdef PROFILE
	pushl c_n
	HPUSH
	pushl c_blk
	movl $0, c_n
	HZERO
	movl $0, c_blk
	call prof_begin
	movl $1, %eax
	xorl %ecx, %ecx
1:	btl %ecx, ohome
	jnc 2f
	movl hg(,%ecx,4), %edx
	btl %edx, ent_live
	adcl $0, %eax
2:	incl %ecx
	cmpl $8, %ecx
	jb 1b
	call prof_end
	popl c_blk
	HPOP
	popl c_n
	.endif
	call load_homes
	call jmp32
	pushl %eax
	movl %esi, %edx			# rel32 to the body
	subl %eax, %edx
	subl $4, %edx
	popl %eax
	movl %edx, (%eax)
	call cold_off
	movl %ebx, %eax
	popl %esi
	popl %ebx
	ret

# cold_begin -- the fast path is done (here is where the slow path comes
# back to): continue in the cold area, where the jcc at o_P1 lands
	.bss
cold_back:	.space 4
	.text
cold_begin:
	movl jit_ptr, %eax
	movl %eax, cold_back
	call cold_on
	movl o_P1, %eax
	jmp patch_here
# cold_end -- jmp back to the main path, leave the cold area
cold_end:
	call jmp32
	movl cold_back, %edx
	subl %eax, %edx
	subl $4, %edx
	movl %edx, (%eax)
	jmp cold_off

# ------------------------------------------------------------------ base guards
# A block that accesses memory through the same base register (not written
# before the access) more than once checks the base once at its start:
# KSEG0 RDRAM range for loads, vtlb_w == 0 for the pages of a stored-to
# range (no code there, identity map).  Those accesses are then one host
# instruction each.  A failing check jumps to a second copy of the block
# compiled with per-access checks (opt_fb), emitted at the end of the unit.

	.bss
	.globl opt_fb
gmin:	.space 32*4		# offset range per base register
gmax:	.space 32*4
gcnt:	.space 32*4		# accesses
gst:	.space 32*4		# 1: stored through
gwr:	.space 4		# registers written so far in the prescan
gok:	.space 4		# guarded bases still holding the checked value
pre_twice:	.space 4
opt_fb:	.space 4		# compiling a fallback copy: no guards, no fall-through
	.text

	.globl opt_pre_reset, opt_pre_insn, opt_guards
opt_pre_reset:
	xorl %ecx, %ecx
1:	movl $0, gcnt(,%ecx,4)
	movl $0, gst(,%ecx,4)
	incl %ecx
	cmpl $32, %ecx
	jb 1b
	movl $0, gwr
	movl $0, gok
	ret

# opt_pre_insn(eax=insn) -- the block prescan sees an instruction
opt_pre_insn:
	pushl %eax
	pushl %ebx
	pushl %ecx
	pushl %edx
	movl %eax, %ebx
	shrl $26, %eax
	xorl %ecx, %ecx			# ecx: 1 store
	cmpl $0x31, %eax		# lwc1
	je 1f
	cmpl $0x39, %eax		# swc1
	je 2f
	cmpl $0x37, %eax		# ld / sd: two words (off, off + 4)
	je 6f
	cmpl $0x3F, %eax
	je 7f
	cmpl $0x20, %eax
	jb 9f
	cmpl $0x2B, %eax
	ja 9f
	cmpl $0x22, %eax		# lwl
	je 9f
	cmpl $0x26, %eax		# lwr
	je 9f
	cmpl $0x27, %eax		# lwu
	je 9f
	cmpl $0x28, %eax
	jb 1f
	cmpl $0x2A, %eax		# swl
	je 9f
2:	movl $1, %ecx
1:	movl %ebx, %eax			# base
	shrl $21, %eax
	andl $31, %eax
	jz 9f
	cmpl $29, %eax
	je 9f
	cmpl $30, %eax
	je 9f
	btl %eax, gwr
	jc 9f
	movswl %bx, %edx		# offset
	cmpl $0, gcnt(,%eax,4)
	jne 3f
	movl %edx, gmin(,%eax,4)
	movl %edx, gmax(,%eax,4)
3:	cmpl gmin(,%eax,4), %edx
	jge 4f
	movl %edx, gmin(,%eax,4)
4:	cmpl gmax(,%eax,4), %edx
	jle 5f
	movl %edx, gmax(,%eax,4)
5:	incl gcnt(,%eax,4)
	orl %ecx, gst(,%eax,4)
	cmpl $0, pre_twice
	je 9f
	movl $0, pre_twice		# the second word of ld / sd
	addl $4, %edx
	jmp 3b
7:	movl $1, %ecx
6:	movl $1, pre_twice
	jmp 1b
9:	movl %ebx, %eax			# its destination is written from here on
	call insn_dest
	btsl %eax, gwr
	popl %edx
	popl %ecx
	popl %ebx
	popl %eax
	ret

# opt_guards() -> eax = label of the fallback copy if checks were emitted,
# else -1
opt_guards:
	pushl %ebx
	pushl %esi
	pushl %edi
	movl $-1, %edi			# label, taken with the first check
	movl $1, %ebx
1:	cmpl $2, gcnt(,%ebx,4)
	jb 8f
	movl gmax(,%ebx,4), %eax	# span (+3: the last word)
	subl gmin(,%ebx,4), %eax
	cmpl $0x0FF0, %eax
	ja 8f
	.ifdef GUARD_NOST		# debugging: loads-only guards
	cmpl $0, gst(,%ebx,4)
	jne 8f
	.endif
	.ifdef GUARD_NONE
	jmp 8f
	.endif
	.ifdef GLO			# debugging: guards only in units (GLO, GHI]
	movl nunits, %eax
	cmpl $GLO, %eax
	jbe 8f
	cmpl $GHI, %eax
	ja 8f
	.endif
	.ifdef GLO
	DMSG "guard blk "
	DHEX c_blk
	DMSG " base "
	DHEX %ebx
	DMSG " min "
	movl gmin(,%ebx,4), %eax
	DHEX %eax
	DMSG " max "
	movl gmax(,%ebx,4), %eax
	DHEX %eax
	DMSG " st "
	movl gst(,%ebx,4), %eax
	DHEX %eax
	DNL
	.endif
	testl %edi, %edi
	jns 2f
	call new_label
	movl %eax, %edi
2:	btsl %ebx, gok
	movl %ebx, %eax
	call g_read
	movl %eax, %ecx
	cmpl $0, gst(,%ebx,4)
	jne 3f
	movl $0x8D, xo			# leal (min - KSEG0)(base), %eax
	movl $EAX, xr
	movl %ecx, xm
	movl gmin(,%ebx,4), %eax
	subl $KSEG0, %eax
	movl %eax, xa
	call E_RM
	movl $7, xr			# cmpl $rdram_eff - span - 3, %eax
	movl $EAX, xm
	movl rdram_eff, %eax
	subl $3, %eax
	subl gmax(,%ebx,4), %eax
	addl gmin(,%ebx,4), %eax
	movl %eax, xi
	call E_RI
	movl $3, %eax			# jae fallback
	movl %edi, %edx
	call jcc_label
	jmp 8f
3:	pushl %ecx			# stores: both ends' pages have vtlb_w == 0
	movl gmin(,%ebx,4), %eax
	call page_check
	popl %ecx
	movl gmax(,%ebx,4), %eax
	addl $3, %eax
	call page_check
8:	incl %ebx
	cmpl $32, %ebx
	jb 1b
	movl %edi, %eax
	popl %edi
	popl %esi
	popl %ebx
	ret

# page_check(ecx=base host reg, eax=offset, edi=fallback label):
# leal off(base), %edx ; shrl $12, %edx ; cmpl $0, vtlb_w(,%edx,4) ; jne fb
page_check:
	movl %eax, xa
	movl $0x8D, xo
	movl $EDX, xr
	movl %ecx, xm
	call E_RM
	movl $0xC1, xo
	movl $5, xr
	movl $EDX, xm
	call E_RR
	movl $12, %eax
	OB
	movl $0x83, xo
	call e_op
	movl $0x3C, %eax
	OB
	movl $0x95, %eax
	OB
	movl $vtlb_w, %eax
	OD
	xorl %eax, %eax
	OB
	movl $5, %eax
	movl %edi, %edx
	jmp jcc_label

# guarded -> CF set if this access (o_rs, o_imm) is covered by a block check
# (keeps ecx/edx: callers hold a g_src result there)
guarded:
	pushl %edx
	movl o_rs, %eax
	btl %eax, gok
	jnc 9f
	movl o_imm, %edx
	cmpl gmin(,%eax,4), %edx
	jl 8f
	cmpl gmax(,%eax,4), %edx
	jg 8f
	popl %edx
	stc
	ret
8:	clc
9:	popl %edx
	ret

# ------------------------------------------------------------------ use/def
# insn_ud(eax=insn) -> eax = GPRs read, edx = GPRs written (masks, r0 never);
# unknown instructions read everything.  Keeps ebx, esi, edi.
	.set U_RS, 1
	.set U_RT, 2
	.set D_RT, 4
	.set D_RD, 8
	.set D_31, 16
	.set U_ALL, 32
	.section .rodata
ud_pri:	.byte 0,0,0,D_31, U_RS|U_RT,U_RS|U_RT,U_RS,U_RS		# special regimm j jal beq bne blez bgtz
	.byte U_RS|D_RT,U_RS|D_RT,U_RS|D_RT,U_RS|D_RT,U_RS|D_RT,U_RS|D_RT,U_RS|D_RT,D_RT	# addi..lui
	.byte 0,0,U_ALL,U_ALL, U_RS|U_RT,U_RS|U_RT,U_RS,U_RS	# cop0 cop1 cop2 - beql bnel blezl bgtzl
	.byte U_RS|D_RT,U_RS|D_RT,U_RS|U_RT|D_RT,U_RS|U_RT|D_RT,U_ALL,U_ALL,U_ALL,U_ALL	# daddi daddiu ldl ldr
	.byte U_RS|D_RT,U_RS|D_RT,U_RS|U_RT|D_RT,U_RS|D_RT,U_RS|D_RT,U_RS|D_RT,U_RS|U_RT|D_RT,U_RS|D_RT	# lb lh lwl lw lbu lhu lwr lwu
	.byte U_RS|U_RT,U_RS|U_RT,U_RS|U_RT,U_RS|U_RT,U_RS|U_RT,U_RS|U_RT,U_RS|U_RT,U_RS	# sb sh swl sw sdl sdr swr cache
	.byte U_RS|D_RT,U_RS,U_RS,U_ALL,U_RS|D_RT,U_RS,U_RS,U_RS|D_RT	# ll lwc1 lwc2 - lld ldc1 ldc2 ld
	.byte U_RS|U_RT|D_RT,U_RS,U_RS,U_ALL,U_RS|U_RT|D_RT,U_RS,U_RS,U_RS|U_RT	# sc swc1 swc2 - scd sdc1 sdc2 sd
ud_spc:	.byte U_RT|D_RD,U_ALL,U_RT|D_RD,U_RT|D_RD, U_RS|U_RT|D_RD,U_ALL,U_RS|U_RT|D_RD,U_RS|U_RT|D_RD	# sll - srl sra sllv - srlv srav
	.byte U_RS,U_RS|D_RD,U_ALL,U_ALL,U_ALL,U_ALL,U_ALL,0	# jr jalr - - syscall break - sync
	.byte D_RD,U_RS,D_RD,U_RS, U_RS|U_RT|D_RD,U_ALL,U_RS|U_RT|D_RD,U_RS|U_RT|D_RD	# mfhi mthi mflo mtlo dsllv - dsrlv dsrav
	.byte U_RS|U_RT,U_RS|U_RT,U_RS|U_RT,U_RS|U_RT,U_RS|U_RT,U_RS|U_RT,U_RS|U_RT,U_RS|U_RT	# mult .. ddivu
	.byte U_RS|U_RT|D_RD,U_RS|U_RT|D_RD,U_RS|U_RT|D_RD,U_RS|U_RT|D_RD,U_RS|U_RT|D_RD,U_RS|U_RT|D_RD,U_RS|U_RT|D_RD,U_RS|U_RT|D_RD
	.byte U_ALL,U_ALL,U_RS|U_RT|D_RD,U_RS|U_RT|D_RD,U_RS|U_RT|D_RD,U_RS|U_RT|D_RD,U_RS|U_RT|D_RD,U_RS|U_RT|D_RD	# - - slt sltu dadd..dsubu
	.byte U_RS|U_RT,U_RS|U_RT,U_RS|U_RT,U_RS|U_RT,U_RS|U_RT,U_ALL,U_RS|U_RT,U_ALL	# traps
	.byte U_RT|D_RD,U_ALL,U_RT|D_RD,U_RT|D_RD,U_RT|D_RD,U_ALL,U_RT|D_RD,U_RT|D_RD	# dsll - dsrl dsra dsll32 - dsrl32 dsra32
	.text
	.globl insn_ud
insn_ud:
	pushl %ebx
	movl %eax, %ebx
	shrl $26, %eax
	jz 1f
	cmpl $1, %eax
	je 2f
	cmpl $0x10, %eax
	je 3f
	cmpl $0x11, %eax
	je 4f
	movzbl ud_pri(%eax), %ecx
	jmp 8f
1:	movl %ebx, %eax			# SPECIAL
	andl $63, %eax
	movzbl ud_spc(%eax), %ecx
	jmp 8f
2:	movl %ebx, %eax			# REGIMM by rt
	shrl $16, %eax
	andl $31, %eax
	movl $U_RS, %ecx
	cmpl $0x0E, %eax
	jbe 8f
	movl $U_ALL, %ecx
	cmpl $0x10, %eax
	jb 8f
	cmpl $0x13, %eax
	ja 8f
	movl $U_RS|D_31, %ecx
	jmp 8f
3:	movl %ebx, %eax			# COP0 by rs: mfc0 / mtc0; CO ops none
	shrl $21, %eax
	andl $31, %eax
	jmp 5f
4:	movl %ebx, %eax			# COP1 by rs: mfc1 cfc1 / mtc1 ctc1; rest none
	shrl $21, %eax
	andl $31, %eax
	xorl %ecx, %ecx
	cmpl $8, %eax
	jae 8f
5:	xorl %ecx, %ecx
	testl $16, %eax
	jnz 8f
	movl $D_RT, %ecx
	cmpl $3, %eax
	jb 8f
	movl $U_RT, %ecx
	cmpl $4, %eax
	jb 9f
	cmpl $7, %eax
	jb 8f
9:	movl $U_ALL, %ecx
8:	xorl %eax, %eax			# masks from the flags
	xorl %edx, %edx
	testl $U_ALL, %ecx
	jz 10f
	movl $-2, %eax
	popl %ebx
	ret
10:	pushl %esi
	movl %ebx, %esi
	shrl $21, %esi
	andl $31, %esi			# rs
	testl $U_RS, %ecx
	jz 11f
	btsl %esi, %eax
11:	movl %ebx, %esi
	shrl $16, %esi
	andl $31, %esi			# rt
	testl $U_RT, %ecx
	jz 12f
	btsl %esi, %eax
12:	testl $D_RT, %ecx
	jz 13f
	btsl %esi, %edx
13:	testl $D_RD, %ecx
	jz 14f
	movl %ebx, %esi
	shrl $11, %esi
	andl $31, %esi
	btsl %esi, %edx
14:	testl $D_31, %ecx
	jz 15f
	orl $0x80000000, %edx
15:	andl $-2, %eax			# never r0
	andl $-2, %edx
	popl %esi
	popl %ebx
	ret

# ud_pure(eax=insn) -> CF set if the instruction only computes its
# destination register (no memory, traps or side effects)
	.globl ud_pure
ud_pure:
	movl %eax, %ecx
	shrl $26, %ecx
	jz 1f
	cmpl $0x08, %ecx		# addi..lui, daddi, daddiu
	jb 8f
	cmpl $0x0F, %ecx
	jbe 9f
	cmpl $0x18, %ecx
	je 9f
	cmpl $0x19, %ecx
	je 9f
8:	clc
	ret
9:	stc
	ret
1:	movl %eax, %ecx
	andl $63, %ecx
	btl %ecx, pure_spc
	ret
	.section .rodata
	.balign 4
	# SPECIAL functs that only write rd: sll srl sra sllv srlv srav (0-7),
	# mfhi mflo dsllv dsrlv dsrav, add..nor slt sltu dadd..dsubu, dsll..dsra32
pure_spc:	.long 0x00D500DD, 0xDD00FCFF
	.text

# live_at(eax=pc) -> eax = GPRs live after the instruction at pc (all if
# outside the block walk)
	.globl live_at
live_at:
	subl la_base, %eax
	shrl $2, %eax
	cmpl la_n, %eax
	jae 1f
	movl la_tab(,%eax,4), %eax
	ret
1:	movl $-2, %eax
	ret

# opt_dead -> CF set if the current instruction only writes a register
# that is dead after it
	.globl opt_dead
opt_dead:
	.ifdef NO_DEAD
	clc
	ret
	.endif
	movl c_insn, %eax
	call ud_pure
	jnc 9f
	movl c_insn, %eax
	call insn_dest
	testl %eax, %eax
	jz 8f				# writes $zero: emission skips it anyway
	pushl %eax
	movl c_pc, %eax
	call live_at
	popl %edx
	btl %edx, %eax
	cmc
	ret
8:	clc
9:	ret

# ------------------------------------------------------------------ templates
# A template that calls no core helper cannot raise an exception or look at
# guest state other than its own fields, so the cache stays: registers it
# reads are written back (kept), %ecx (template scratch) is evicted, and
# registers it writes are dropped (homes reloaded) afterwards.

# opt_tpl_before -- for the current instruction (c_insn)
	.globl opt_tpl_before, opt_tpl_after
opt_tpl_before:
	pushl %ebx
	pushl %esi
	call cop1_class			# FPU templates read FPRs from memory
	jne 1f
	call fp_flush
1:	movl $ECX, %eax			# template scratch
	call h_evict
	call cu1_pre			# a COP1 template's CU1 check, done here (cold)
	movl c_insn, %eax
	call insn_ud
	movl %eax, %esi			# registers read
	xorl %ebx, %ebx
1:	cmpl $ESP, %ebx
	je 2f
	cmpl $EBP, %ebx
	je 2f
	movl hg(,%ebx,4), %edx
	testl %edx, %edx
	js 2f
	btl %edx, %esi
	jnc 2f
	cmpl $0, gk(,%edx,4)		# (stale home under a constant: below)
	jne 2f
	cmpl $0, hd(,%ebx,4)
	je 2f
	movl %ebx, %eax
	call store_g
	movl $0, hd(,%ebx,4)
2:	incl %ebx
	cmpl $8, %ebx
	jb 1b
	andl gkm, %esi			# constants it reads
3:	bsfl %esi, %ebx
	jz 5f
	btrl %ebx, %esi
	cmpl $0, gkd(,%ebx,4)
	je 4f
	cmpl $29, %ebx
	je 4f
	cmpl $30, %ebx
	je 4f
	movl %ebx, %eax
	movl gv(,%ebx,4), %edx
	call storei_g
	movl $0, gkd(,%ebx,4)
4:	jmp 3b
5:	popl %esi
	popl %ebx
	ret

# opt_tpl_after -- the template wrote its destination registers in gpr[]
opt_tpl_after:
	pushl %ebx
	pushl %esi
	movl c_insn, %eax
	call insn_ud
	andl $~(3 << 29), %edx		# $sp / $fp live in their host registers
	movl %edx, %esi
1:	bsfl %esi, %ebx
	jz 9f
	btrl %ebx, %esi
	btrl %ebx, gok
	movl $0, gk(,%ebx,4)
	btrl %ebx, gkm
	movl $0, gkd(,%ebx,4)
	movl gh(,%ebx,4), %eax
	testl %eax, %eax
	js 1b
	movl $0, hd(,%eax,4)
	btl %eax, ohome
	jc 2f
	movl $-1, hg(,%eax,4)		# cached copy is stale: drop it
	movl $-1, gh(,%ebx,4)
	jmp 1b
2:	movl %ebx, %edx			# a home: reload
	call load_g
	jmp 1b
9:	popl %esi
	popl %ebx
	ret

# cu1_pre -- before a COP1-class template: the CU1 check (emit_cur would
# otherwise emit one that raises with the cache not written back)
cu1_pre:
	movl c_insn, %eax
	shrl $26, %eax
	cmpl $0x11, %eax		# COP1
	je cu1_check
	movl %eax, %ecx
	andl $0x37, %ecx		# lwc1 ldc1 swc1 sdc1
	cmpl $0x31, %ecx
	je cu1_check
	cmpl $0x35, %ecx
	je cu1_check
	ret

# ------------------------------------------------------------------ linking
# opt_far(eax=target vaddr in KSEG0 RDRAM, outside this unit) -- the edge
# after a block (cache written back, c_n final): charge, yield at the slice
# end, else "jmp X".  X starts as a cold resolver that finds the target's
# entry stub in blk_tab, re-points the jmp straight at it and jumps; while
# the target is not compiled it leaves for the dispatcher.  A killed target
# stub forwards (codetrack.s dead_entry), so links never go stale.
	.globl opt_far
	.bss
of_t:	.space 4
of_p:	.space 4
	.text
opt_far:
	movl %eax, of_t
	movl $2, o_cat
	call prof_begin
	call charge
	movl $0xE, %eax			# jle yield (cold)
	call jcc32
	pushl %eax
	call jmp32			# jmp resolver (re-pointed when linked)
	movl %eax, of_p
	xorl %eax, %eax
	call prof_end
	call cold_on
	popl %eax
	call patch_here			# yield
	movl of_t, %eax
	call exit_pc
	movl of_p, %eax			# resolver
	call patch_here
	movl $0x8B, xo			# movl blk_tab[phys], %ecx
	movl $ECX, xr
	movl of_t, %eax
	leal blk_tab-0x80000000(%eax), %eax
	movl %eax, xa
	call E_RA
	movl $0x85, xo			# testl %ecx, %ecx
	movl $ECX, xr
	movl $ECX, xm
	call E_RR
	movl $4, %eax			# jz miss
	call jcc32
	pushl %eax
	movl $0x81, xo			# cmpl $T, -4(%ecx)
	movl $7, xr
	movl $ECX, xm
	movl $-4, xa
	call E_RM
	movl of_t, %eax
	OD
	movl $5, %eax			# jne miss
	call jcc32
	pushl %eax
	movl $0x89, xo			# movl %ecx, %eax
	movl $ECX, xr
	movl $EAX, xm
	call E_RR
	movl $0x2D, %eax		# subl $P + 4, %eax
	OB
	movl of_p, %eax
	addl $4, %eax
	OD
	movl $0xA3, %eax		# movl %eax, P
	OB
	movl of_p, %eax
	OD
	movl $0xFF, %eax		# jmp *%ecx
	OB
	movl $0xE1, %eax
	OB
	popl %eax			# miss
	call patch_here
	popl %eax
	call patch_here
	movl of_t, %eax
	call exit_pc
	call cold_off
	movl $3, o_cat
	ret

# ------------------------------------------------------------------ register jumps
# opt_save_btarget(eax=guest register) -- movl its value, btarget
	.globl opt_save_btarget, opt_jr
opt_save_btarget:
	call g_src
	testl %ecx, %ecx
	je 1f
	movl $EAX, %eax			# via %eax
	call mov_desc
	movl $EAX, %edx
1:	movl %edx, xr
	movl $btarget, xa
	movl $0x89, xo
	jmp E_RA

# opt_jr(eax=guest register, edx=1: the target is in btarget) -- after the
# delay slot, cache written back: target -> %eax, charge, yield at the slice
# end; then an inline cache "cmpl $last, %eax ; jne miss ; jmp last_entry",
# the cold miss path doing the full lookup and re-pointing the cache.
# A cached entry stays valid: killed entry stubs forward (codetrack.s).
	.bss
oj_cmp:	.space 4		# address of the cached target imm32
oj_jmp:	.space 4		# address of the cached entry rel32
	.text
opt_jr:
	movl $2, o_cat
	pushl %eax
	pushl %edx
	call prof_begin
	popl %edx
	popl %eax
	testl %edx, %edx
	jz 1f
	movl $EAX, xr			# movl btarget, %eax
	movl $btarget, xa
	movl $0x8B, xo
	call E_RA
	jmp 2f
1:	call g_src			# rs -> %eax
	movl $EAX, %eax
	call mov_desc
2:	call charge
	movl $0xE, %eax			# jle yield (cold)
	call jcc32
	pushl %eax
	movl $0x3D, xo			# cmpl $-1, %eax (patched: last target)
	call e_op
	movl jit_ptr, %eax
	movl %eax, oj_cmp
	movl $-1, %eax
	OD
	movl $5, %eax			# jne miss (cold)
	call jcc32
	pushl %eax
	call jmp32			# jmp last entry (patched)
	movl %eax, oj_jmp
	xorl %eax, %eax
	call prof_end
	call cold_on
	popl %eax			# miss: full lookup
	call patch_here
	movl oj_jmp, %eax		# (until patched the jmp goes here too)
	call patch_here
	.ifdef PROFILE			# count misses: 15 host, no guest instructions
	pushl c_n
	HPUSH
	movl $0, c_n
	HZERO
	pushl in_stub
	call prof_begin
	movl $15, %eax
	call prof_end
	popl in_stub
	HPOP
	popl c_n
	.endif
	movl $0xA8, %eax		# testb $3, %al
	OB
	movl $3, %eax
	OB
	movl $5, %eax			# jnz exit (the dispatcher raises AdEL)
	call jcc32
	pushl %eax
	movl $0x8D, xo			# leal KSEG0(%eax), %edx
	movl $EDX, xr
	movl $EAX, xm
	movl $0x80000000, xa
	call E_RM
	movl $7, xr			# cmpl $rdram_eff, %edx
	movl $EDX, xm
	movl rdram_eff, %eax
	movl %eax, xi
	call E_RI
	movl $3, %eax			# jae exit
	call jcc32
	pushl %eax
	movl $0x8B, xo			# movl blk_tab(%edx), %ecx
	movl $ECX, xr
	movl $0x8A, %eax
	call e_op_rm_disp32		# (ModRM 10 001 010 + disp32)
	movl $0x85, xo			# testl %ecx, %ecx
	movl $ECX, xr
	movl $ECX, xm
	call E_RR
	movl $4, %eax			# jz exit
	call jcc32
	pushl %eax
	movl $0x39, xo			# cmpl %eax, -4(%ecx)
	movl $EAX, xr
	movl $ECX, xm
	movl $-4, xa
	call E_RM
	movl $5, %eax			# jne exit
	call jcc32
	pushl %eax
	movl $0xA3, %eax		# movl %eax, last target
	OB
	movl oj_cmp, %eax
	OD
	movl $0x89, xo			# movl %ecx, %edx ; subl $P + 4, %edx
	movl $ECX, xr
	movl $EDX, xm
	call E_RR
	movl $0x81, xo
	movl $5, xr
	call E_RR
	movl oj_jmp, %eax
	addl $4, %eax
	OD
	movl $0x89, xo			# movl %edx, P
	movl $EDX, xr
	movl oj_jmp, %eax
	movl %eax, xa
	call E_RA
	movl $0xFF, %eax		# jmp *%ecx
	OB
	movl $0xE1, %eax
	OB
	movl $4, %ebx			# exits
5:	popl %eax
	call patch_here
	decl %ebx
	jnz 5b
	movl $tpl_X_EAXEXIT, %eax
	call emit_tpl
	popl %eax			# yield (target in %eax too)
	call patch_here
	movl $tpl_X_EAXEXIT, %eax
	call emit_tpl
	call cold_off
	movl $3, o_cat
	ret

# e_op_rm_disp32(al = ModRM) -- xo, ModRM, disp32 blk_tab (for the lookup)
e_op_rm_disp32:
	pushl %eax
	call e_op
	popl %eax
	OB
	movl $blk_tab, %eax
	OD
	ret

# ------------------------------------------------------------------ x87 cache
# Within a block, single-precision FPR values live on the x87 stack: lwc1
# from a direct address is one flds, add/sub/mul/div.s work on stack slots
# or memory operands, swc1 to a direct address stores from the stack.
# Entries are keyed by the FPR's 32-bit view address (FR-aware, from
# fill_fields); index 0 is the bottom, st(i) of entry k is fpn - 1 - k.
# The block runs at 24-bit precision (fpu_cw_s, same rounding) from its
# first cached operation, so every result is rounded like the hardware's
# (and like the templates' compute-then-fstps).  Edges and FPU templates
# write dirty entries back and empty the stack (fp_flush); slow paths write
# them back without popping (fp_sync).
	.set FPMAX, 7
	.set LZMAX, 6
	.bss
	.globl fpn
fpn:	.space 4		# entries on the x87 stack
fppc:	.space 4		# precision control switched to single
fpa:	.space 8*4		# FPR address per entry
fpd:	.space 8*4		# entry differs from memory
fpnum:	.space 8*4		# its FPR number (liveness)
	.globl o_ffmask
o_ffmask:	.space 4	# FPRs an edge write-back keeps (liveness)
o_flive:	.space 4	# FPRs live after the current instruction
o_fnum:	.space 4		# fp_push: the result's FPR number
lzc:	.space 4		# remembered loads: FPR = guest word at base + disp
lza:	.space LZMAX*4		# FPR address (32-bit view)
lzn:	.space LZMAX*4		# FPR number
lzg:	.space LZMAX*4		# base guest register
lzo:	.space LZMAX*4		# displacement
	.text

# fp_find(eax=address) -> eax = entry or -1 (keeps ecx? no; edx kept)
fp_find:
	movl fpn, %ecx
1:	decl %ecx
	js 2f
	cmpl fpa(,%ecx,4), %eax
	jne 1b
	movl %ecx, %eax
	ret
2:	movl $-1, %eax
	ret

# fp_x(eax=two-byte x87 register op) -- emit it (counted)
fp_x:
	movl %eax, xo
	jmp e_op

# fp_begin -- first cached operation of the block: single precision
fp_begin:
	ret				# (compiled code always runs at single precision)
	cmpl $0, fppc
	jne 1f
	movl $1, fppc
	movl $0xD9, xo			# fldcw fpu_cw_s
	movl $5, xr
	movl $fpu_cw_s, xa
	jmp E_RA
1:	ret

# fp_room -- a push is coming: keep the stack at most FPMAX deep
fp_room:
	cmpl $FPMAX, fpn
	jb 1f
	call fp_flush
	jmp fp_begin
1:	ret

# fp_flush -- dirty entries to memory, stack empty, precision back
	.globl fp_flush
fp_flush:
	pushl %ebx
	movl fpn, %ebx
1:	decl %ebx
	js 3f
	cmpl $0, fpd(,%ebx,4)
	je 2f
	.ifndef FPC_NODEAD
	.ifdef FDLO
	cmpl $FDLO, nunits
	jbe 5f
	cmpl $FDHI, nunits
	ja 5f
	.endif
	movl fpnum(,%ebx,4), %eax	# dead from here: just pop it
	btl %eax, o_ffmask
	.ifdef FDLO
	jc 5f
	DMSG "dead fpr store skipped: blk "
	DHEX c_blk
	DMSG " fpr "
	DHEX %eax
	DMSG " mask "
	DHEX o_ffmask
	DMSG " pc "
	DHEX c_pc
	DNL
	jmp 2f
	.endif
	jnc 2f
5:
	.endif
	movl $0xD9, xo			# fstps FPR
	movl $3, xr
	movl fpa(,%ebx,4), %eax
	movl %eax, xa
	call E_RA
	jmp 1b
2:	movl $0xDDD8, %eax		# fstp %st(0)
	call fp_x
	jmp 1b
3:	movl $0, fpn
	call lz_flush			# remembered loads still live: to memory
	cmpl $0, fppc
	je 4f
	movl $0, fppc
	movl $0xD9, xo			# fldcw fpu_cw
	movl $5, xr
	movl $fpu_cw, xa
	call E_RA
4:	popl %ebx
	ret

# fp_sync -- (slow paths) dirty entries to memory, stack unchanged
fp_sync:
	call lz_sync
	pushl %ebx
	movl fpn, %ebx
1:	decl %ebx
	js 9f
	cmpl $0, fpd(,%ebx,4)
	je 1b
	movl fpn, %eax			# st(i)
	subl %ebx, %eax
	decl %eax
	jz 2f
	addl $0xD9C0, %eax		# fld %st(i) ; fstps FPR
	call fp_x
	movl $3, xr
	jmp 3f
2:	movl $2, xr			# fsts FPR
3:	movl $0xD9, xo
	movl fpa(,%ebx,4), %eax
	movl %eax, xa
	call E_RA
	jmp 1b
9:	popl %ebx
	ret

# fp_totop(eax=entry) -- fxch it to st(0) (entries swap places)
fp_totop:
	movl fpn, %ecx
	decl %ecx
	cmpl %ecx, %eax
	je 9f
	pushl %eax
	pushl %ecx
	negl %eax
	addl %ecx, %eax			# st(i) = top - k
	addl $0xD9C8, %eax		# fxch %st(i)
	call fp_x
	popl %ecx
	popl %eax
	movl fpa(,%eax,4), %edx		# swap entries k and top
	xchgl %edx, fpa(,%ecx,4)
	movl %edx, fpa(,%eax,4)
	movl fpd(,%eax,4), %edx
	xchgl %edx, fpd(,%ecx,4)
	movl %edx, fpd(,%eax,4)
	movl fpnum(,%eax,4), %edx
	xchgl %edx, fpnum(,%ecx,4)
	movl %edx, fpnum(,%eax,4)
9:	ret

# fp_drop(eax=address) -- memory now has the newer value: forget the entry
	.globl fp_drop
fp_drop:
	call fp_find
	testl %eax, %eax
	js 9f
	call fp_totop
	movl $0xDDD8, %eax		# fstp %st(0)
	call fp_x
	decl fpn
9:	ret

# fp_store_entry(eax=address) -- memory gets the cached value (kept)
	.globl fp_store_entry
fp_store_entry:
	pushl %eax
	call fp_find
	popl %edx
	testl %eax, %eax
	js 9f
	cmpl $0, fpd(,%eax,4)
	je 9f
	movl $0, fpd(,%eax,4)
	movl %edx, xa
	movl fpn, %ecx			# st(i)
	subl %eax, %ecx
	decl %ecx
	jz 1f
	leal 0xD9C0(%ecx), %eax		# fld %st(i) ; fstps
	call fp_x
	movl $3, xr
	jmp 2f
1:	movl $2, xr			# fsts
2:	movl $0xD9, xo
	jmp E_RA
9:	ret

# fp_push(eax=address) -- a value was just pushed (fpn not counting it):
# it is the FPR's new value
fp_push:
	pushl %eax
	call fp_find
	popl %edx
	testl %eax, %eax
	js 1f
	movl $1, fpd(,%eax,4)		# fstp %st(fpn - k): into its slot, pop
	movl o_fnum, %ecx
	movl %ecx, fpnum(,%eax,4)
	movl fpn, %ecx
	subl %eax, %ecx
	leal 0xDDD8(%ecx), %eax
	jmp fp_x
1:	movl fpn, %ecx			# a new entry on top
	movl %edx, fpa(,%ecx,4)
	movl $1, fpd(,%ecx,4)
	movl o_fnum, %eax
	movl %eax, fpnum(,%ecx,4)
	incl fpn
	ret

	.section .rodata
fpo_reg:	.long 0xD8C0, 0xD8E0, 0xD8C8, 0xD8F0	# add sub mul div st(0), st(i)
fpo_mem:	.long 0, 4, 1, 6			# D8 /n: the same with m32
	.text

# .Lfpop -- add.s sub.s mul.s div.s fd, fs, ft: fs to the top (in place if
# it dies here, else a copy; from a remembered load or memory if not on the
# stack), then the operation with ft (a slot, a remembered load as a memory
# operand, or the FPR in memory); the result becomes fd
.Lfpop:
	movl c_insn, %edi
	andl $63, %edi
	cmpl $3, %edi
	jbe 5f
	cmpl $7, %edi			# sqrt abs mov neg
	jbe .Lfpun
	cmpl $0x0C, %edi		# round trunc ceil floor .w
	jb .Lno
	cmpl $0x0F, %edi
	jbe .Lfpcvtw
	cmpl $0x24, %edi		# cvt.w
	je .Lfpcvtw
	cmpl $0x30, %edi		# c.cond
	jae .Lfpcmp
	jmp .Lno
5:
	call cu1_check
	call fp_begin
	call fp_room
	movl c_pc, %eax
	call flive_at
	movl %eax, o_flive
	movl o_sa, %eax			# (the result's FPR number)
	movl %eax, o_fnum
	movl fv+K_FS*4, %eax
	call fp_find
	movl %eax, %esi			# fs entry
	testl %esi, %esi
	js 2f
	.ifdef FPC_NOINPL
	jmp 1f
	.endif
	movl o_rd, %eax			# fs dies here and is not also ft: in place
	btl %eax, o_flive
	jc 1f
	movl fv+K_FT*4, %eax
	cmpl fv+K_FS*4, %eax
	je 1f
	movl %esi, %eax
	call fp_totop
	xorl %ebx, %ebx
	call fpop_ft
	call fp_round
	movl fpn, %ecx			# the top is fd now
	decl %ecx
	movl fv+K_FD*4, %eax
	call fp_kill			# (an older slot of fd is stale)
	movl fpn, %ecx
	decl %ecx
	movl fv+K_FD*4, %eax
	movl %eax, fpa(,%ecx,4)
	movl o_sa, %eax
	movl %eax, fpnum(,%ecx,4)
	movl $1, fpd(,%ecx,4)
	movl fv+K_FD*4, %eax
	call lz_forget
	jmp .Lyes
1:	movl fpn, %eax			# copy: fld %st(i)
	subl %esi, %eax
	decl %eax
	addl $0xD9C0, %eax
	call fp_x
	jmp 3f
2:	movl fv+K_FS*4, %eax		# remembered load: flds off(base)
	call lz_find
	testl %eax, %eax
	js 4f
	pushl %eax
	call lz_opnd
	movl $0xD9, xo
	movl $0, xr
	call E_RM
	popl %eax
	movl o_rd, %ecx			# (fs dead after: forget it, unless it is
	btl %ecx, o_flive		# also ft: fpop_ft still reads it)
	jc 3f
	movl fv+K_FT*4, %ecx
	cmpl fv+K_FS*4, %ecx
	je 3f
	call lz_remove
	jmp 3f
4:	movl $0xD9, xo			# flds FS
	movl $0, xr
	movl fv+K_FS*4, %eax
	movl %eax, xa
	call E_RA
3:	movl $1, %ebx			# (ft's st index is one deeper now)
	call fpop_ft
	call fp_round
	movl fv+K_FD*4, %eax
	call fp_push
	movl fv+K_FD*4, %eax
	call lz_forget
	jmp .Lyes

# fpop_ft(edi=funct, ebx=extra depth) -- st(0) op= ft
fpop_ft:
	movl fv+K_FT*4, %eax
	call fp_find
	testl %eax, %eax
	js 1f
	movl fpn, %ecx			# a slot
	subl %eax, %ecx
	decl %ecx
	addl %ebx, %ecx
	movl fpo_reg(,%edi,4), %eax
	addl %ecx, %eax
	jmp fp_x
1:	movl fv+K_FT*4, %eax		# a remembered load: memory operand
	call lz_find
	testl %eax, %eax
	js 2f
	pushl %eax
	call lz_opnd
	movl $0xD8, xo
	movl fpo_mem(,%edi,4), %eax
	movl %eax, xr
	call E_RM
	popl %eax
	movl o_rt, %ecx			# (ft dead after: forget it)
	btl %ecx, o_flive
	jc 9f
	jmp lz_remove
2:	movl $0xD8, xo			# the FPR in memory
	movl fpo_mem(,%edi,4), %eax
	movl %eax, xr
	movl fv+K_FT*4, %eax
	movl %eax, xa
	jmp E_RA
9:	ret

# fp_kill(eax=address, ecx=entry to keep or -1) -- other slots holding
# that FPR are stale: unnamed (popped at the flush, never stored)
fp_kill:
	movl fpn, %edx
1:	decl %edx
	js 9f
	cmpl %ecx, %edx
	je 1b
	cmpl fpa(,%edx,4), %eax
	jne 1b
	movl $0, fpa(,%edx,4)
	movl $0, fpd(,%edx,4)
	jmp 1b
9:	ret

# fp_lazy_ld -- lwc1 ft, off(base) with a direct address (CF clear): the
# FPR's old values are dead; if it is read later, remember the guest word
fp_lazy_ld:
	.ifdef LZLO
	cmpl $LZLO, nunits
	jbe 7f
	cmpl $LZHI, nunits
	jbe 6f
7:	stc
	ret
6:
	.endif
	.ifdef LZBLK
	cmpl $LZBLK, c_blk
	jne 7b
	.endif
	call fp_direct
	jc 9f
	movl o_fpd, %eax		# old values of ft: stale
	movl $-1, %ecx
	call fp_kill
	movl o_fpd, %eax
	call lz_forget
	movl c_pc, %eax			# never read: nothing at all
	call flive_at
	movl o_rt, %edx
	btl %edx, %eax
	jnc 8f
	cmpl $LZMAX, lzc		# full: the oldest to memory
	jb 1f
	xorl %eax, %eax
	call lz_mat
1:
	.ifdef LZLO
	DMSG "lazy: blk "
	DHEX c_blk
	DMSG " pc "
	DHEX c_pc
	DNL
	.endif
	movl lzc, %ecx
	movl o_fpd, %eax
	movl %eax, lza(,%ecx,4)
	movl o_rt, %eax
	movl %eax, lzn(,%ecx,4)
	movl o_rs, %eax
	movl %eax, lzg(,%ecx,4)
	movl o_imm, %eax
	movl %eax, lzo(,%ecx,4)
	incl lzc
8:	clc
9:	ret

# lz_find(eax=FPR address) -> eax = remembered load or -1
lz_find:
	movl lzc, %ecx
1:	decl %ecx
	js 2f
	cmpl lza(,%ecx,4), %eax
	jne 1b
	movl %ecx, %eax
	ret
2:	movl $-1, %eax
	ret

# lz_remove(eax=index)
lz_remove:
	decl lzc
	movl lzc, %ecx
	movl lza(,%ecx,4), %edx
	movl %edx, lza(,%eax,4)
	movl lzn(,%ecx,4), %edx
	movl %edx, lzn(,%eax,4)
	movl lzg(,%ecx,4), %edx
	movl %edx, lzg(,%eax,4)
	movl lzo(,%ecx,4), %edx
	movl %edx, lzo(,%eax,4)
	ret

# lz_forget(eax=FPR address) -- its remembered load is stale
lz_forget:
	call lz_find
	testl %eax, %eax
	js 1f
	jmp lz_remove
1:	ret

# lz_opnd(eax=index) -- xm/xa = its guest word as a host memory operand
lz_opnd:
	movl lzo(,%eax,4), %ecx
	movl %ecx, xa
	movl lzg(,%eax,4), %eax
	cmpl $29, %eax
	je 1f
	pushl xa
	call g_read			# (unchanged since: lz_base would have run)
	call lock
	popl xa
	movl %eax, xm
	ret
1:	movl $ESP, xm
	ret

# lz_emit(eax=index) -- movl off(base), %eax ; movl %eax, FPR
lz_emit:
	pushl lza(,%eax,4)
	call lz_opnd
	movl $0x8B, xo
	movl $EAX, xr
	call E_RM
	popl xa
	movl $0x89, xo
	movl $EAX, xr
	jmp E_RA

# lz_mat(eax=index) -- the remembered load to the FPR in memory, forgotten
lz_mat:
	pushl %eax
	call lz_emit
	popl %eax
	jmp lz_remove

# lz_spill -- before a guest store: remembered loads still read later go to
# memory, the others are forgotten
lz_spill:
	pushl %ebx
	movl c_pc, %eax
	call flive_at
	movl %eax, %ebx
	movl c_insn, %eax		# and what this instruction itself reads
	call insn_fud
	orl %eax, %ebx
1:	movl lzc, %eax
	decl %eax
	js 9f
	movl lzn(,%eax,4), %ecx
	btl %ecx, %ebx
	jc 2f
	call lz_remove
	jmp 1b
2:	call lz_mat
	jmp 1b
9:	popl %ebx
	ret

# lz_flush -- (fp_flush) live ones (o_ffmask) to memory; all forgotten
lz_flush:
1:	movl lzc, %eax
	decl %eax
	js 9f
	movl lzn(,%eax,4), %ecx
	btl %ecx, o_ffmask
	jc 2f
	call lz_remove
	jmp 1b
2:	call lz_mat
	jmp 1b
9:	ret

# lz_sync -- (slow paths, cold) every remembered load to memory, kept.
# Never changes the register cache (the hot path did not run this): the
# base from its register if cached, else from gpr[] into %edx
lz_sync:
	pushl %ebx
	xorl %ebx, %ebx
1:	cmpl lzc, %ebx
	jae 9f
	movl lzo(,%ebx,4), %eax
	movl %eax, xa
	movl lzg(,%ebx,4), %eax
	movl $ESP, xm
	cmpl $29, %eax
	je 3f
	cmpl $0, gk(,%eax,4)		# (a base is never a known constant here)
	jne 2f
	movl gh(,%eax,4), %ecx
	testl %ecx, %ecx
	js 2f
	movl %ecx, xm
	jmp 3f
2:	movl %eax, %edx			# movl gpr[base], %edx
	movl $EDX, %eax
	pushl xa
	call load_g
	popl xa
	movl $EDX, xm
3:	movl $0x8B, xo			# movl off(base), %eax ; movl %eax, FPR
	movl $EAX, xr
	call E_RM
	movl lza(,%ebx,4), %eax
	movl %eax, xa
	movl $0x89, xo
	movl $EAX, xr
	call E_RA
	incl %ebx
	jmp 1b
9:	popl %ebx
	ret

# lz_base(eax=guest register about to change) -- loads through it: now
lz_base:
	pushl %ebx
	pushl %esi
	movl %eax, %esi
	movl lzc, %ebx
1:	decl %ebx
	js 9f
	cmpl lzg(,%ebx,4), %esi
	jne 1b
	movl %ebx, %eax
	call lz_mat
	movl lzc, %ebx			# (indices moved: rescan)
	jmp 1b
9:	popl %esi
	popl %ebx
	ret

# flive_at(eax=pc) -> eax = FPRs live after it (all outside the walk)
	.globl flive_at
flive_at:
	subl la_base, %eax
	shrl $2, %eax
	cmpl la_n, %eax
	jae 1f
	movl fla_tab(,%eax,4), %eax
	ret
1:	movl $-1, %eax
	ret

# cop1_class -> ZF set if c_insn is a COP1-class instruction
cop1_class:
	movl c_insn, %eax
	shrl $26, %eax
	cmpl $0x11, %eax
	je 1f
	andl $0x37, %eax
	cmpl $0x31, %eax
	je 1f
	cmpl $0x35, %eax
1:	ret

# fp_save / fp_restore -- around a helper call on a slow path: the helper
# (device emulation, RSP task HLE...) may use the x87 itself, at double
# precision, with an empty stack.  fnsave also reinitialises the FPU.
	.bss
fpsave:	.space 108
	.text
fp_save:
	call fp_live
	jz 1f
	movl $0xDD, xo			# fnsave fpsave ; fldcw fpu_cw
	movl $6, xr
	movl $fpsave, xa
	call E_RA
	movl $0xD9, xo
	movl $5, xr
	movl $fpu_cw, xa
	jmp E_RA
1:	ret
fp_restore:
	call fp_live
	jz 1f
	movl $0xDD, xo			# frstor fpsave
	movl $4, xr
	movl $fpsave, xa
	jmp E_RA
1:	ret
fp_live:				# ZF clear if the x87 holds block state
	movl fpn, %eax
	orl fppc, %eax
	ret

# fp_round -- FPC_EXACT: round st(0) to single through memory
	.bss
fptmp:	.space 4
	.text
fp_round:
	.ifdef FPC_EXACT
	movl $0xD9, xo			# fstps fptmp ; flds fptmp
	movl $3, xr
	movl $fptmp, xa
	call E_RA
	movl $0, xr
	jmp E_RA
	.endif
	ret

# opt_hle_call(eax=native routine) -> eax = rel32 to patch: "declined".
# movl $routine, %eax ; call hle_thunk ; testl %eax, %eax ; jz declined
	.globl opt_hle_call
opt_hle_call:
	movl %eax, %edx
	movl $EAX, %eax
	call mov_ri
	movl $hle_thunk, %eax
	call call32
	movl $0x85, xo
	movl $EAX, xr
	movl $EAX, xm
	call E_RR
	movl $4, %eax
	jmp jcc32

# opt_hle_epc(eax=entry) -- movl $entry, hle_epc (the hooked routine's
# address, for natives that may resume the call later)
	.globl opt_hle_epc
opt_hle_epc:
	pushl %eax
	movl $0xC7, xo
	movl $0, xr
	movl $hle_epc, xa
	call E_RA
	popl %eax
	OD
	ret

# opt_hle_switch -- after opt_hle_call: a native that switched threads
# returns 2: cmpl $2, %eax ; je (cold) charge and leave at pc
	.globl opt_hle_switch
opt_hle_switch:
	movl $7, xr
	movl $EAX, xm
	movl $2, xi
	call E_RI
	movl $4, %eax
	call jcc32
	pushl %eax
	call cold_on
	movl (%esp), %eax
	call patch_here
	movl c_n, %edx
	movl %edx, fv+K_CYC*4
	movl $tpl_X_JX, %eax
	call emit_tpl
	call cold_off
	addl $4, %esp
	ret

# ------------------------------------------------------------------ inline calls
# A jal to a tiny library routine (unit.s try_inline) becomes the routine's
# work in place, after the link, the delay slot and the write-back (FPU
# work: Status.CU1 checked, else the ordinary call); the body reads its arguments from gpr[] / fpr[] and
# leaves in gpr[] / fpr[] / guest memory exactly what the guest routine's
# instructions would leave (the templates' high-word and tag conventions
# included), temporaries aside.  Bodies are copied from the snippets below
# (one patched imm32 each at most) and use only %eax %ecx %edx (free after
# opt_flush: %ecx is never a home).
	.section .rodata
	.balign 4
	# per kind: start, end, host instructions (usual path), offset of the
	# patched imm32 or -1, offset of a rel32 to the ordinary call or -1,
	# offset of a rel32 to "charge, leave at the return point" or -1
sn_tab:	.long 0, 0, 0, -1, -1, -1, 0, 0
	.long sn_sqrt, sn_get, 3, -1, -1, -1, 0, 0		# 1 sqrtf
	.long sn_get, sn_ushr, 2, SN_GET_A, -1, -1, 0, 0	# 2 lui v0 ; jr ra ; lw v0
	.long sn_ushr, sn_sshr, 20, -1, -1, -1, 0, 0	# 3 __ull_rshift
	.long sn_sshr, sn_shl, 20, -1, -1, -1, 0, 0	# 4 __ll_rshift
	.long sn_shl, sn_sins, 20, -1, -1, -1, 0, 0	# 5 __ll_lshift
	.long sn_sins, sn_coss, 14, SN_SINS_T, -1, -1, 0, 0	# 6 sins
	.long sn_coss, sn_v2p, 19, SN_COSS_T, -1, -1, 0, 0	# 7 coss
	.long sn_v2p, sn_dis, 8, -1, SN_V2P_J, -1, 0, 0	# 8 osVirtualToPhysical
	.long sn_dis, sn_res, 7, -1, -1, -1, 0, 0		# 9 __osDisableInt
	.long sn_dis, sn_res, 7, -1, -1, -1, 0, 0		# 10 (older SDK)
	.long sn_res, sn_sinp, 12, -1, SN_RES_J, SN_RES_X, 0, 0	# 11 __osRestoreInt
	.long sn_sinp, sn_cosp, 14, SN_SINP_T, -1, -1, 0, 0	# 12 sins (PM's build)
	.long sn_cosp, sn_end, 17, SN_COSP_T, -1, -1, 0, 0	# 13 coss (PM's build)
	# sqrtf: jr ra ; sqrt.s f0, f12 (the SQRT.S template: blocks run at
	# single precision)
sn_sqrt:
	flds fpr+12*8
	fsqrt
	fstps fpr
	# lui v0, hi ; jr ra ; lw v0, lo(v0): the low word only, as LW's
sn_get:
	movl 0x7FFFFFFC, %eax
	.set SN_GET_A, . - 4 - sn_get
	movl %eax, gpr+2*8
	# IDO's 64-bit helpers (a0:a1 op a2:a3): the four argument stores, the
	# 64-bit shift (count a3 & 63, as DSRLV / DSRAV / DSLLV), then v1 by
	# dsll32 + dsra32 = {lo, lo, tag 0}, v0 by dsra32 = {hi, hi, tag lo}
	.macro SHX op
	movl gpr+4*8, %edx
	movl %edx, (%esp)
	movl gpr+5*8, %eax
	movl %eax, 4(%esp)
	movl gpr+6*8, %ecx
	movl %ecx, 8(%esp)
	movl gpr+7*8, %ecx
	movl %ecx, 12(%esp)
	.if \op == 0
	shrdl %cl, %edx, %eax
	shrl %cl, %edx
	testb $32, %cl
	jz 1f
	movl %edx, %eax
	xorl %edx, %edx
	.elseif \op == 1
	shrdl %cl, %edx, %eax
	sarl %cl, %edx
	testb $32, %cl
	jz 1f
	movl %edx, %eax
	sarl $31, %edx
	.else
	shldl %cl, %eax, %edx
	shll %cl, %eax
	testb $32, %cl
	jz 1f
	movl %eax, %edx
	xorl %eax, %eax
	.endif
1:	movl %edx, gpr+2*8
	movl %edx, gpr+2*8+4
	movl %eax, gpr_tag+2*4
	movl %eax, gpr+3*8
	movl %eax, gpr+3*8+4
	movl $0, gpr_tag+3*4
	.endm
sn_ushr: SHX 0
sn_sshr: SHX 1
sn_shl:	SHX 2
	# sins (a0): sw a0, 0(sp); i = (a0 & 0xffff) >> 4; T[i & 0x3ff], or
	# T[0x3ff - (i & 0x3ff)] if i & 0x400; negated (s16) if i & 0x800; v0
	# low word.  Halfword k of the word-native table (T 4-aligned) is host
	# T + 2 * (k ^ 1).  Each taken side path is 2 guest instructions more.
	.macro SINS
	movzwl %ax, %eax
	shrl $4, %eax
	movl %eax, %edx
	andl $0x3FF, %edx
	testl $0x400, %eax
	jz 1f
	xorl $0x3FF, %edx
	subl $2, cyc_left
1:	xorl $1, %edx
	movswl 0x7FFFFFFC(,%edx,2), %edx
	.endm
	.macro SINS2 c800=2
	testl $0x800, %eax
	jz 2f
	negl %edx
	movswl %dx, %edx
	subl $\c800, cyc_left
2:	movl %edx, gpr+2*8
	.endm
sn_sins:
	movl gpr+4*8, %eax
	movl %eax, (%esp)
	SINS
	.set SN_SINS_T, . - 4 - sn_sins
	SINS2
	# coss (a0) = sins((a0 + 0x4000) & 0xffff) through its frame: a0 at
	# 24(sp - 24), ra at 20(sp - 24), sins's a0 at 0(sp - 24)
sn_coss:
	movl gpr+4*8, %eax
	movl %eax, (%esp)
	movl gpr+31*8, %edx
	movl %edx, -4(%esp)
	addl $0x4000, %eax
	movzwl %ax, %eax
	movl %eax, -24(%esp)
	SINS
	.set SN_COSS_T, . - 4 - sn_coss
	SINS2
	# osVirtualToPhysical, as the native hle_v2p: KSEG0 / KSEG1 -> v0 =
	# a0 & 0x1FFFFFFF (set_v0: low, tag, high); else the ordinary call
sn_v2p:
	movl gpr+4*8, %eax
	leal -0x80000000(%eax), %edx
	cmpl $0x40000000, %edx
	jae .+0x7FFFFFFF		# (rel32 patched)
	.set SN_V2P_J, . - 4 - sn_v2p
	andl $0x1FFFFFFF, %eax
	movl %eax, gpr+2*8
	movl %eax, gpr_tag+2*4
	movl $0, gpr+2*8+4
	# __osDisableInt: v0 = Status & IE (low word, as andi), Status &= ~IE.
	# Only IE changes, so no interrupt can follow: unlike its mtc0 (which
	# ends a block) it needs no trip through the dispatcher.  (The newer
	# SDKs' re-check of __OSGlobalIntMask after the mtc0 has nothing to
	# see here: nothing runs in between.)
sn_dis:
	movl cop0+12*4, %eax
	movl %eax, %edx
	andl $1, %eax
	movl %eax, gpr+2*8
	andl $~1, %edx
	movl %edx, cop0+12*4
	movl $1, irq_check
	# __osRestoreInt (a0 = 0 or 1, else the ordinary call): Status |= a0;
	# an interrupt it makes deliverable (the dispatcher's test) is taken
	# at the return point (charge, leave), the guest's own nops and jr
	# being all that is left of the routine
sn_res:
	movl gpr+4*8, %eax
	testl $~1, %eax
	jnz .+0x7FFFFFFF
	.set SN_RES_J, . - 4 - sn_res
	orl cop0+12*4, %eax
	movl %eax, cop0+12*4
	movl $1, irq_check
	testl $6, %eax			# EXL ERL
	jnz 1f
	testl $1, %eax			# IE
	jz 1f
	andl cop0+13*4, %eax		# IM & IP
	testl $0xFF00, %eax
	jnz .+0x7FFFFFFF
	.set SN_RES_X, . - 4 - sn_res
1:
	# PM's (GCC) sins: the same table walk (lhu, then sll / sra 16: the
	# same s16), no store; its negated path is one instruction shorter
sn_sinp:
	movl gpr+4*8, %eax
	SINS
	.set SN_SINP_T, . - 4 - sn_sinp
	SINS2 -1
	# PM's coss: ra at 16(sp - 24), then sins (a0 + 0x4000)
sn_cosp:
	movl gpr+31*8, %edx
	movl %edx, -8(%esp)
	movl gpr+4*8, %eax
	addl $0x4000, %eax
	SINS
	.set SN_COSP_T, . - 4 - sn_cosp
	SINS2 -1
sn_end:
	.text

# opt_inl_body(eax=kind, edx=patched value) -- copy the kind's snippet
	.bss
	.globl inl_gp
inl_gp:	.space 4		# rel32 of the jump to the ordinary call, or 0
inl_gx:	.space 4		# rel32 of the jump to leave at the return point
	.text
	.globl opt_inl_body
opt_inl_body:
	pushl %esi
	pushl %edi
	pushl %ebx
	shll $5, %eax
	leal sn_tab(%eax), %ebx
	movl (%ebx), %esi
	movl 4(%ebx), %ecx
	subl %esi, %ecx
	movl jit_ptr, %edi
	movl %edi, %eax
	rep movsb
	movl 12(%ebx), %ecx
	testl %ecx, %ecx
	js 1f
	movl %edx, (%eax,%ecx)
1:	movl 16(%ebx), %ecx		# its jump to the ordinary call
	testl %ecx, %ecx
	js 3f
	leal (%eax,%ecx), %edx
	movl %edx, inl_gp
3:	movl 20(%ebx), %ecx		# its jump to leave at the return point
	testl %ecx, %ecx
	js 4f
	addl %ecx, %eax
	movl %eax, inl_gx
4:	movl %edi, jit_ptr
	cmpl $0, in_stub
	jne 2f
	movl 8(%ebx), %eax
	addl %eax, c_host
	movl o_cat, %edx
	addl %eax, c_cat(,%edx,4)
2:	popl %ebx
	popl %edi
	popl %esi
	ret

# opt_inl_cu1 -- testl $CU1, Status ; jz to the ordinary call (the guest
# routine raises Coprocessor Unusable itself); nothing if the block
# checked it already
	.globl opt_inl_cu1, opt_inl_slow, opt_inl_def
opt_inl_cu1:
	cmpl $0, c_cu1
	jne 9f
	movl $0xF7, xo
	movl $0, xr
	movl $cop0+12*4, xa
	call E_RA
	movl $0x20000000, %eax
	OD
	movl $4, %eax
	call jcc32
	movl %eax, inl_gp
9:	ret

# opt_inl_edge(eax=target) -- (INL_EDGE, verification) the call's own
# edge as opt_far has it: charge, yield to the routine at the slice end
	.globl opt_inl_edge
opt_inl_edge:
	pushl %eax
	call charge
	movl $0xE, %eax			# jle yield (cold)
	call jcc32
	pushl %eax
	call cold_on
	popl %eax
	call patch_here
	popl %eax
	call exit_pc
	jmp cold_off

# opt_inl_exit(eax=return point) -- after the body (c_n final): the cold
# "charge and leave at the return point" a snippet may jump to
	.globl opt_inl_exit
opt_inl_exit:
	cmpl $0, inl_gx
	je 9f
	pushl %eax
	call cold_on
	movl inl_gx, %eax
	call patch_here
	movl $0, inl_gx
	call charge
	popl %eax
	call exit_pc
	jmp cold_off
9:	ret

# opt_inl_slow -> eax = 0 if no check jumps here, else 1 (placed)
opt_inl_slow:
	movl inl_gp, %eax
	testl %eax, %eax
	jz 9f
	movl $0, inl_gp
	call patch_here
	movl $1, %eax
9:	ret

# opt_inl_def(eax=guest register) -- the body wrote it in gpr[]: forget a
# constant or cached copy, reload a home (as opt_tpl_after)
opt_inl_def:
	btrl %eax, gok
	movl $0, gk(,%eax,4)
	btrl %eax, gkm
	movl $0, gkd(,%eax,4)
	movl gh(,%eax,4), %ecx
	testl %ecx, %ecx
	js 9f
	movl $0, hd(,%ecx,4)
	btl %ecx, ohome
	jc 1f
	movl $-1, hg(,%ecx,4)
	movl $-1, gh(,%eax,4)
	ret
1:	movl %eax, %edx
	movl %ecx, %eax
	jmp load_g
9:	ret

# ------------------------------------------------------------------ FPR use/def
# insn_fud(eax=insn) -> eax = FPRs read, edx = FPRs written (by number;
# a 64-bit operand reads both registers of its pair, a 64-bit result
# writes only the named one: conservative for either FR mode).  Keeps
# ebx, esi, edi, ebp.
	.globl insn_fud
insn_fud:
	pushl %ebx
	movl %eax, %ebx
	xorl %eax, %eax
	xorl %edx, %edx
	movl %ebx, %ecx
	shrl $26, %ecx
	cmpl $0x11, %ecx
	je 5f
	cmpl $0x31, %ecx		# lwc1 / ldc1: ft written
	je 1f
	cmpl $0x35, %ecx
	je 1f
	cmpl $0x39, %ecx		# swc1: ft read
	je 2f
	cmpl $0x3D, %ecx		# sdc1: the pair read
	je 3f
	popl %ebx
	ret
1:	call fud_ft
	movl %eax, %edx
	xorl %eax, %eax
	popl %ebx
	ret
2:	call fud_ft
	popl %ebx
	ret
3:	call fud_ft
	call fud_pair
	popl %ebx
	ret
5:	movl %ebx, %ecx			# COP1 by rs
	shrl $21, %ecx
	andl $31, %ecx
	cmpl $16, %ecx
	jae 10f
	testl %ecx, %ecx			# mfc1: fs read
	je 6f
	cmpl $1, %ecx			# dmfc1: its pair
	je 7f
	cmpl $4, %ecx			# mtc1, dmtc1: fs written
	je 8f
	cmpl $5, %ecx
	je 8f
	popl %ebx			# cfc1 ctc1 bc1: no FPR
	ret
6:	call fud_fs
	popl %ebx
	ret
7:	call fud_fs
	call fud_pair
	popl %ebx
	ret
8:	call fud_fs
	movl %eax, %edx
	xorl %eax, %eax
	popl %ebx
	ret
10:	cmpl $22, %ecx			# formats S D W L
	jae 19f
	call fud_fs			# every operation reads fs
	movl %ebx, %ecx			# arithmetic (0..3) and compares read ft
	andl $63, %ecx
	cmpl $4, %ecx
	jb 11f
	cmpl $0x30, %ecx
	jb 12f
11:	call fud_ft
12:	movl %ebx, %ecx			# 64-bit formats (D, L): pairs
	shrl $21, %ecx
	andl $31, %ecx
	cmpl $17, %ecx
	je 14f
	cmpl $21, %ecx
	jne 15f
14:	call fud_pair
15:	xorl %edx, %edx			# compares write no FPR; others fd
	movl %ebx, %ecx
	andl $63, %ecx
	cmpl $0x30, %ecx
	jae 16f
	movl %ebx, %ecx
	shrl $6, %ecx
	andl $31, %ecx
	btsl %ecx, %edx
16:	popl %ebx
	ret
19:	movl $-1, %eax			# unknown: reads everything
	xorl %edx, %edx
	popl %ebx
	ret
fud_ft:					# eax |= bit(ft) (ebx = insn)
	movl %ebx, %ecx
	shrl $16, %ecx
	andl $31, %ecx
	btsl %ecx, %eax
	ret
fud_fs:
	movl %ebx, %ecx
	shrl $11, %ecx
	andl $31, %ecx
	btsl %ecx, %eax
	ret
fud_pair:				# each read register's pair partner too
	movl %eax, %ecx
	andl $0x55555555, %ecx
	addl %ecx, %ecx
	orl %ecx, %eax
	movl %eax, %ecx
	shrl $1, %ecx
	andl $0x55555555, %ecx
	orl %ecx, %eax
	ret

# ------------------------------------------------------------------ more FPU
# fs_top -> eax = 0: fs's own slot is the top now (it dies here), 1: a copy
# (or a load) was pushed.  Uses o_flive, o_rd (fs), fv FS / FT.
fs_top:
	movl fv+K_FS*4, %eax
	call fp_find
	testl %eax, %eax
	js 2f
	movl o_rd, %ecx			# dies here: its slot
	btl %ecx, o_flive
	jc 1f
	call fp_totop
	xorl %eax, %eax
	ret
1:	movl fpn, %ecx			# live on: fld %st(i)
	subl %eax, %ecx
	decl %ecx
	leal 0xD9C0(%ecx), %eax
	call fp_x
	movl $1, %eax
	ret
2:	movl fv+K_FS*4, %eax		# a remembered load: flds off(base)
	call lz_find
	testl %eax, %eax
	js 3f
	pushl %eax
	call lz_opnd
	movl $0xD9, xo
	movl $0, xr
	call E_RM
	popl %eax
	movl o_rd, %ecx
	btl %ecx, o_flive
	jc 4f
	call lz_remove
4:	movl $1, %eax
	ret
3:	movl $0xD9, xo			# flds FS
	movl $0, xr
	movl fv+K_FS*4, %eax
	movl %eax, xa
	call E_RA
	movl $1, %eax
	ret

# fd_result(eax = fs_top's answer) -- the top is fd's new value
fd_result:
	testl %eax, %eax
	jnz 1f
	movl fpn, %ecx			# fs's slot becomes fd
	decl %ecx
	movl fv+K_FD*4, %eax
	call fp_kill
	movl fpn, %ecx
	decl %ecx
	movl fv+K_FD*4, %eax
	movl %eax, fpa(,%ecx,4)
	movl o_sa, %eax
	movl %eax, fpnum(,%ecx,4)
	movl $1, fpd(,%ecx,4)
	jmp 2f
1:	movl o_sa, %eax
	movl %eax, o_fnum
	movl fv+K_FD*4, %eax
	call fp_push
2:	movl fv+K_FD*4, %eax
	jmp lz_forget

# fp_pre -- the common start of a single-precision operation
fp_pre:
	call cu1_check
	call fp_begin
	call fp_room
	movl c_pc, %eax
	call flive_at
	movl %eax, o_flive
	ret

# .Lfpun -- sqrt.s / abs.s / mov.s / neg.s fd, fs
	.section .rodata
fpun_op:	.long 0xD9FA, 0xD9E1, 0, 0xD9E0	# fsqrt fabs - fchs
	.text
.Lfpun:
	call fp_pre
	call fs_top
	pushl %eax
	movl fpun_op-16(,%edi,4), %eax
	testl %eax, %eax
	jz 1f
	call fp_x
1:	popl %eax
	call fd_result
	jmp .Lyes

# .Lfpcvtsw -- cvt.s.w fd, fs: fildl from the integer's memory
.Lfpcvtsw:
	movl c_insn, %eax
	andl $63, %eax
	cmpl $0x20, %eax
	jne .Lno
	call fp_pre
	movl fv+K_FS*4, %eax		# a float of fs on the stack: its bits first
	call fp_store_entry
	movl fv+K_FS*4, %eax
	call lz_find
	testl %eax, %eax
	js 1f
	call lz_opnd			# fildl off(base)
	movl $0xDB, xo
	movl $0, xr
	call E_RM
	jmp 2f
1:	movl $0xDB, xo			# fildl FS
	movl $0, xr
	movl fv+K_FS*4, %eax
	movl %eax, xa
	call E_RA
2:	movl $1, %eax
	call fd_result
	jmp .Lyes

# .Lfpcvtw -- round/trunc/ceil/floor/cvt.w.s fd, fs: fistpl FD (fd now holds
# an integer: no cached float of it)
	.section .rodata
fpcw_tab:	.long fpu_cw_near, fpu_cw_trunc, fpu_cw_ceil, fpu_cw_floor
	.text
.Lfpcvtw:
	call fp_pre
	call fs_top
	testl %eax, %eax		# fs's own slot: fistp pops it
	jnz 1f
	decl fpn
	jmp 2f
1:
2:	cmpl $0x24, %edi		# fixed rounding: fldcw around
	je 3f
	movl $0xD9, xo
	movl $5, xr
	movl fpcw_tab-0x30(,%edi,4), %eax
	movl %eax, xa
	call E_RA
3:	movl $0xDB, xo			# fistpl FD
	movl $3, xr
	movl fv+K_FD*4, %eax
	movl %eax, xa
	call E_RA
	cmpl $0x24, %edi
	je 4f
	movl $0xD9, xo			# fldcw fpu_cw_s
	movl $5, xr
	movl $fpu_cw_s, xa
	call E_RA
4:	movl fv+K_FD*4, %eax		# older floats of fd: stale
	movl $-1, %ecx
	call fp_kill
	movl fv+K_FD*4, %eax
	call lz_forget
	jmp .Lyes

# .Lfpcmp -- c.cond.s fs, ft: fucomp, fnstsw %ax, sahf (P5: no fucomip; the
# same ZF/PF/CF), then FCR31 bit 23 like FCOND
.Lfpcmp:
	call fp_pre
	movl o_rd, %eax			# (fs's value stays: a copy to compare)
	pushl o_flive
	btsl %eax, o_flive
	call fs_top
	popl o_flive
	movl fv+K_FT*4, %eax
	call fp_find
	testl %eax, %eax
	js 1f
	movl fpn, %ecx			# ft in a slot: fucomp %st(i) (pops the copy)
	subl %eax, %ecx			# (one deeper: the copy)
	leal 0xDDE8(%ecx), %eax
	call fp_x
	jmp 5f
1:	movl fv+K_FT*4, %eax		# else ft pushed: fxch, fucomp st(1), fstp
	call lz_find
	testl %eax, %eax
	js 2f
	call lz_opnd
	movl $0xD9, xo
	movl $0, xr
	call E_RM
	jmp 3f
2:	movl $0xD9, xo
	movl $0, xr
	movl fv+K_FT*4, %eax
	movl %eax, xa
	call E_RA
3:	movl $0xD9C9, %eax		# fxch %st(1): fs copy on top
	call fp_x
	movl $0xDDE9, %eax		# fucomp %st(1)
	call fp_x
	movl $0xDDD8, %eax		# fstp %st(0)
	call fp_x
5:	movl $0xDFE0, %eax		# fnstsw %ax ; sahf
	call fp_x
	movl $0x9E, xo
	call e_op
	movl %edi, %eax			# FCOND (c & 7), with %dl as scratch
	andl $7, %eax
	jmp *fcond_tab(,%eax,4)
	.section .rodata
fcond_tab:	.long 10f, 11f, 12f, 13f, 14f, 15f, 16f, 17f
	.text
10:	movl $0x31, xo			# false: xorl %eax, %eax
	movl $EAX, xr
	movl $EAX, xm
	call E_RR
	jmp 20f
11:	movl $0x0F9A, %eax		# un: setp
	jmp 18f
12:	movl $0x0F94, %eax		# eq: sete + setnp
	jmp 19f
13:	movl $0x0F94, %eax		# ueq: sete
	jmp 18f
14:	movl $0x0F92, %eax		# olt: setb + setnp
	jmp 19f
15:	movl $0x0F92, %eax		# ult: setb
	jmp 18f
16:	movl $0x0F96, %eax		# ole: setbe + setnp
	jmp 19f
17:	movl $0x0F96, %eax		# ule: setbe
18:	movl %eax, xo			# setcc %al ; movzbl %al, %eax
	movl $0, xr
	movl $EAX, xm
	call E_RR
	jmp 21f
19:	movl %eax, xo			# setcc %al ; setnp %dl ; andb %dl, %al
	movl $0, xr
	movl $EAX, xm
	call E_RR
	movl $0x0F9B, xo
	movl $EDX, xm
	call E_RR
	movl $0x20, xo
	movl $EDX, xr
	movl $EAX, xm
	call E_RR
21:	movl $0x0FB6, xo
	movl $EAX, xr
	movl $EAX, xm
	call E_RR
20:	movl $0xC1, xo			# shll $23, %eax
	movl $4, xr
	movl $EAX, xm
	call E_RR
	movl $23, %eax
	OB
	movl $4, xr			# andl $~0x800000, fcr31
	movl $fcr31, xa
	movl $~0x00800000, xi
	call E_AI
	movl $0x09, xo			# orl %eax, fcr31
	movl $EAX, xr
	movl $fcr31, xa
	call E_RA
	jmp .Lyes
