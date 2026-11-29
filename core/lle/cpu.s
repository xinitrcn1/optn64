# optn64 LLE core: VR4300 interpreter -- state, step loop, exceptions,
# interrupts, event scheduler, COP0.
#
# One instruction per step, in program order, with the architectural
# delay-slot model: cur_pc executes while pc/npc hold the next two
# addresses; a taken branch or jump replaces npc, and the instruction after
# a branch is marked as in a delay slot (ds_cur) so exceptions there report
# EPC = branch, Cause.BD = 1.  Exceptions unwind straight back to the step
# loop.  Time is counted in CPU cycles (93.75 MHz); scheduler ticks are two
# cycles, the rate of COP0 Count (VR4300 User's Manual, NEC, ch. 6).
#
# Behaviour follows the NEC VR4300 User's Manual and n64-systemtest
# (https://github.com/lemmy-64/n64-systemtest), whose expectations were
# measured on hardware.

	.include "defs.inc"
	.include "lle.inc"

# ------------------------------------------------------------------ state
	.bss
	.balign 64
	.globl gpr, r_hi, r_lo, fpr, cop0, pc, fcr31, fcr0
	.globl npc, cur_pc, ds_cur, ds_next, cop0_hi, llbit
	.globl cyc_lo, cyc_hi, icount
# Dump layout (link.s dbg_dump_state, tools/n64state.py): gpr hi lo fpr
# cop0 (low words) pc -- keep these contiguous and in this order.
gpr:		.space 32*8
r_hi:		.space 8
r_lo:		.space 8
fpr:		.space 32*8
cop0:		.space 32*4		# low words (all COP0 registers)
pc:		.space 4		# next instruction to execute
cop0_hi:	.space 32*4		# high words of the 64-bit registers
npc:		.space 4		# the one after it
cur_pc:		.space 4		# instruction executing now
	.globl pc_hi, npc_hi, cur_hi
pc_hi:		.space 4		# (the PC is 64-bit: high words)
npc_hi:		.space 4
cur_hi:		.space 4
ds_cur:		.space 4		# it is in a branch delay slot
ds_next:	.space 4		# the next one will be
fcr31:		.space 4
fcr0:		.space 4
llbit:		.space 4
	.globl exc_keep_ce
exc_keep_ce:	.space 4
c0_latch:	.space 8		# last value written to COP0 (unused regs read it)
cyc_lo:		.space 4		# CPU cycles since power-on
cyc_hi:		.space 4
icount:		.space 4		# retired instructions (Random)
rnd_base:	.space 4		# icount when Wired was written
count_off:	.space 4		# Count = cycles/2 + count_off
loop_esp:	.space 4		# host stack of the step loop
ev_time:	.space EV_N*4		# event times, ticks
ev_on:		.space EV_N*4
ev_dead:	.space 4		# nearest event, in cycles (low word)
hilo_ready:	.space 4		# cycle at which HI/LO are written (mult/div)
	.globl ev_on, tlb_refill, irq_check, fpu_cw
tlb_refill:	.space 4		# pending refill: 1 TLB, 2 XTLB
irq_check:	.space 4		# (common code sets it; checked every step anyway)
fpu_cw:		.space 4		# x87 control word for the guest rounding mode
	.globl trace_ring
trace_ring:	.space 65536*4+4	# taken-branch targets (debug dumps)
	.text

	.section .rodata
	.balign 4
	.globl fpu_cw_near, fpu_cw_floor, fpu_cw_ceil, fpu_cw_trunc
fpu_cw_near:	.long 0x027F		# 53-bit significand, all exceptions masked
fpu_cw_trunc:	.long 0x0E7F
fpu_cw_ceil:	.long 0x0A7F
fpu_cw_floor:	.long 0x067F
ev_handler:
	.long vi_field, timer_fire, ai_done, sp_done, pi_done
	.text

# ------------------------------------------------------------------ time

# time_now() -> eax = ticks (cycles / 2), modulo 2^32
	.globl time_now
time_now:				# ticks: half the CPU clock, in the
	movl cyc_lo, %eax		# phase a Count write set
	movl cyc_hi, %edx
	addl count_ph, %eax
	adcl $0, %edx
	shrdl $1, %edx, %eax
	ret

# count_now() -> eax = COP0 Count
# Count runs at half the CPU clock; a write to it restarts the half-cycle
# phase (n64-systemtest "Timing: Half cycle calibration")
	.globl count_now
count_now:
	cmpl $0, cnt_pend
	jne 2f
1:	call time_now
	addl count_off, %eax
	ret
2:	movl cyc_lo, %eax
	subl cnt_land, %eax
	jns 3f
	movl cnt_val, %eax
	ret
3:	movl $0, cnt_pend
	jmp 1b
	.bss
count_ph:	.space 4
	.text

# ev_schedule(eax=event, edx=ticks from now)
	.globl ev_schedule
ev_schedule:
	pushl %eax
	pushl %edx
	call time_now
	popl %edx
	popl %ecx
	addl %edx, %eax
	movl %eax, ev_time(,%ecx,4)
	movl $1, ev_on(,%ecx,4)
	jmp ev_recompute

# ev_cancel(eax=event)
	.globl ev_cancel
ev_cancel:
	movl $0, ev_on(,%eax,4)
	jmp ev_recompute

# ev_recompute -- ev_dead = cycle of the nearest enabled event
ev_recompute:
	pushl %ebx
	call time_now
	movl $0x40000000, %edx		# nothing within 2^30 ticks: re-check then
	xorl %ecx, %ecx
1:	cmpl $0, ev_on(,%ecx,4)
	je 2f
	movl ev_time(,%ecx,4), %ebx
	subl %eax, %ebx
	jns 3f
	xorl %ebx, %ebx			# overdue
3:	cmpl %edx, %ebx
	jae 2f
	movl %ebx, %edx
2:	incl %ecx
	cmpl $EV_N, %ecx
	jb 1b
	addl %edx, %edx			# ticks -> cycles, from the last tick edge
	movl cyc_lo, %eax
	addl count_ph, %eax
	andl $~1, %eax
	subl count_ph, %eax
	addl %edx, %eax
	movl %eax, ev_dead
	popl %ebx
	ret

# run_events -- fire everything due
run_events:
	pushl %ebx
	xorl %ebx, %ebx
1:	cmpl $0, ev_on(,%ebx,4)
	je 2f
	call time_now
	subl ev_time(,%ebx,4), %eax
	js 2f
	movl $0, ev_on(,%ebx,4)
	call *ev_handler(,%ebx,4)
2:	incl %ebx
	cmpl $EV_N, %ebx
	jb 1b
	popl %ebx
	jmp ev_recompute

# ------------------------------------------------------------------ Count/Compare

timer_resched:
	call count_now
	movl cop0+C0_COMPARE*4, %edx
	subl %eax, %edx			# Count ticks until it equals Compare
	jnz 1f
	movl $0x40000000, %edx		# equal now: next match is 2^32 away
1:	cmpl $0x40000000, %edx
	jbe 2f
	movl $0x40000000, %edx		# far: re-check on the way
2:	movl $EV_TIMER, %eax
	jmp ev_schedule

timer_fire:
	call count_now
	cmpl cop0+C0_COMPARE*4, %eax
	jne timer_resched
	orl $CAUSE_IP7, cop0+C0_CAUSE*4
	jmp timer_resched

# fetch_piped: the VR4300 fetches an instruction two stages before it
# executes, so a store cannot change the instruction two slots after it
# (n64-systemtest icache "Self-modifying code within basic block (cycle
# accurate)").  Executing cur, the word at npc is fetched already; a latch
# of two holds them.  Only KSEG0/KSEG1 fetches are made early (they cannot
# fault); anything else, or a redirect, fetches at execute time.
	.bss
fl_a:	.space 8			# address, word (for pc)
fl_b:	.space 8			# (for npc)
fl_av:	.space 4
fl_bv:	.space 4
fl_am:	.space 4			# the early fetch missed the I-cache
fl_bm:	.space 4
fl_redo:	.space 4
	.text
	.globl fetch_flush_latch, fetch_stall
fetch_flush_latch:
	movl $0, fl_av
	movl $0, fl_bv
	movl $0, fl_redo
	ret
# fetch_stall: a data-side stall (CACHE, line fill or write-back) holds
# the fetch of npc, which was made as this instruction started: it is made
# again after the stall (an I-cache fill it did is undone).  The fetch for
# pc, a stage further on, stands (n64-systemtest icache self-modifying
# code tests, cycle accurate and not).
fetch_stall:
	cmpl $0, fl_bv
	je 2f
	movl $0, fl_bv
	movl $1, fl_redo
	cmpl $0, fl_bm
	je 2f
	movl fl_b, %eax
	call fl_drop
2:	ret
fl_drop:				# invalidate the I-cache line of vaddr eax
	shrl $5, %eax
	andl $511, %eax
	movl $0, ic_flags(,%eax,4)
	ret
fetch_piped:
	cmpl $0, fl_av			# the latched word for cur?
	je 1f
	cmpl fl_a, %eax
	jne 1f
	cmpl $-1, %edx
	jne 1f
	movl fl_a+4, %eax
	jmp 2f
1:	call fetch
2:	pushl %eax
	movl fl_b, %eax			# shift: npc's latch becomes pc's
	movl %eax, fl_a
	movl fl_b+4, %eax
	movl %eax, fl_a+4
	movl fl_bv, %eax
	movl %eax, fl_av
	movl fl_bm, %eax
	movl %eax, fl_am
	movl $0, fl_bv
	call fl_prefetch
	popl %eax
	ret
fl_prefetch:				# fetch npc now, if it cannot fault
	cmpl $-1, npc_hi
	jne 3f				# (kernel mode, KSEG0/KSEG1)
	movl cop0+C0_STATUS*4, %eax
	testl $6, %eax			# EXL/ERL: kernel
	jnz 4f
	testl $0x18, %eax
	jnz 3f
4:
	movl npc, %eax
	cmpl $0x80000000, %eax
	jb 3f
	cmpl $0xC0000000, %eax
	jae 3f
	testl $3, %eax
	jnz 3f
	movl %eax, fl_b
	movl $-1, %edx
	movl $0, ic_missed
	call fetch
	movl %eax, fl_b+4
	movl ic_missed, %eax
	movl %eax, fl_bm
	movl $1, fl_bv
3:	ret

# ------------------------------------------------------------------ step loop

	.globl cpu_run
cpu_run:
	movl %esp, loop_esp
	movl pc, %eax
	cltd
	movl %edx, pc_hi
	addl $4, %eax
	adcl $0, %edx
	movl %eax, npc
	movl %edx, npc_hi
	movl $0, ds_next
	movl $0x20000000, cop0+C0_ENTRYHI*4	# (anything; IPL3 leaves junk)
	movl $0, cop0+C0_ENTRYHI*4
	movl $31, cop0+C0_RANDOM*4
	movl $0x00000A00, fcr0		# FPU implementation/revision
	call timer_resched
.Lstep:
	movl $0, gpr			# r0 reads zero
	movl $0, gpr+4
	cmpl $0, rsp_run		# the RSP keeps pace with the CPU
	je 1f
	call rsp_catch_up
1:
	movl cyc_lo, %eax		# events due?
	subl ev_dead, %eax
	jns .Levents
.Lirq:	movl cop0+C0_STATUS*4, %eax	# interrupts: IE && !EXL && !ERL
	xorl %ecx, %ecx			# and a pending enabled one: the line
	movl %eax, %edx
	andl $7, %edx
	cmpl $1, %edx
	jne 1f
	andl cop0+C0_CAUSE*4, %eax
	testl $0xFF00, %eax
	setnz %cl
1:	movl irq_d1, %edx		# taken when it was up after each of the
	movl %ecx, irq_d1		# last two instructions (n64-systemtest
	andl %edx, %ecx			# SoftwareInterrupt hazards)
	jnz .Linterrupt
.Lfetch:
	movl ds_next, %edx
	movl %edx, ds_cur
	movl $0, ds_next
	movl pc_hi, %edx		# cur = pc, pc = npc, npc += 4 (64-bit)
	movl %edx, cur_hi
	movl pc, %eax
	movl %eax, cur_pc
	movl npc, %ecx
	movl %ecx, pc
	movl npc_hi, %edx
	movl %edx, pc_hi
	addl $4, %ecx
	adcl $0, %edx
	movl %ecx, npc
	movl %edx, npc_hi
	movl cur_hi, %edx
	call fetch_piped		# edx:eax = cur -> instruction
	movl %eax, %ebx
	movl %eax, cur_insn
	movl $1, %ecx			# one pipeline cycle per instruction
	movl ld_dest, %edx		# load interlock: the previous load's
	testl %edx, %edx		# rt against this instruction's raw rs
	jz 2f				# and rt fields, used or not
	movl $0, ld_dest		# (n64-systemtest "CPU register dependency")
	movl %ebx, %eax			# COP1 moves: rs is a sub-opcode;
	shrl $26, %eax			# LWC1/LDC1/SWC1/SDC1: rt is an FPR
	movzbl il_fields(%eax), %eax
	testl $1, %eax
	jz 5f
	pushl %eax
	movl %ebx, %eax
	shrl $21, %eax
	andl $31, %eax
	cmpl %edx, %eax
	popl %eax
	je 3f
5:	testl $2, %eax
	jz 2f
	movl %ebx, %eax
	shrl $16, %eax
	andl $31, %eax
	cmpl %edx, %eax
	jne 2f
3:	incl %ecx
2:	movl fp_dest, %edx		# FPU result used by the next FPU
	testl %edx, %edx		# operation (fs or ft): one cycle
	jz 2f				# (n64-systemtest "COP1 register
	movl $0, fp_dest		# dependency")
	decl %edx
	movl %ebx, %eax
	andl $0xFE000000, %eax
	cmpl $0x46000000, %eax		# COP1 with CO set
	jne 2f
	movl %ebx, %eax
	shrl $11, %eax
	andl $31, %eax
	cmpl %edx, %eax
	je 8f
	movl %ebx, %eax
	shrl $16, %eax
	andl $31, %eax
	cmpl %edx, %eax
	jne 2f
8:	incl %ecx
2:	movl %ebx, %eax			# (D)MTC0 to Random, EntryLo0/1, 7 and
	andl $0xFFC00000, %eax		# EntryHi takes two cycles
	cmpl $0x40800000, %eax
	je 6f
	cmpl $0x40A00000, %eax
	jne 7f
6:	movl %ebx, %eax
	shrl $11, %eax
	andl $31, %eax
	btl %eax, mtc0_slow
	adcl $0, %ecx
7:	addl %ecx, cyc_lo
	adcl $0, cyc_hi
	incl icount
	movl %ebx, %eax
	shrl $26, %eax
	call *op_primary(,%eax,4)
	cmpl $0, fl_redo		# a stall: fetch npc again
	je 9f
	movl $0, fl_redo
	call fl_prefetch
9:	movl cur_insn, %eax		# a load (or MFC0/DMFC0) delays its rt
	movl %eax, %edx
	shrl $26, %edx
	cmpb $0, ld_prod(%edx)
	je .Lstep
	cmpl $0x10, %edx
	jne 4f
	testl $0x03C00000, %eax		# COP0: only MFC0 / DMFC0
	jnz .Lstep
4:	shrl $16, %eax
	andl $31, %eax
	movl %eax, ld_dest
	jmp .Lstep
	.section .rodata
il_fields:				# fields an interlock compares: 1 rs, 2 rt
	.byte 3,3,3,3,3,3,3,3, 3,3,3,3,3,3,3,3
	.byte 3,2,3,3,3,3,3,3, 3,3,3,3,3,3,3,3	# COP1: rt only
	.byte 3,3,3,3,3,3,3,3, 3,3,3,3,3,3,3,3
	.byte 3,1,3,3,3,1,3,3, 3,1,3,3,3,1,3,3	# LWC1 LDC1 SWC1 SDC1: rs only
	.balign 4
mtc0_slow:	.long 0x0000048E		# Random EntryLo0 EntryLo1 7 EntryHi
ld_prod:				# primary opcodes that load into rt
	.byte 0,0,0,0,0,0,0,0, 0,0,0,0,0,0,0,0
	.byte 1,0,0,0,0,0,0,0, 0,0,1,1,0,0,0,0	# COP0 (MFC0), LDL, LDR
	.byte 1,1,1,1,1,1,1,1, 0,0,0,0,0,0,0,0	# LB .. LWU
	.byte 1,0,0,0,1,0,0,1, 0,0,0,0,0,0,0,0	# LL, LLD, LD
	.text
	.bss
	.globl cur_insn, fp_dest
irq_d1:		.space 4		# the interrupt line one instruction ago
rnd_base_old:	.space 4		# Random before a Wired write lands
rnd_wired_old:	.space 4
cnt_land:	.space 4		# cycle a Count write lands
cnt_val:	.space 4
cnt_pend:	.space 4
cur_insn:	.space 4
fp_dest:	.space 4		# fd + 1 of the last FPU operation
ld_dest:	.space 4
	.text

.Levents:
	call run_events
	jmp .Lirq

.Linterrupt:				# taken before the instruction at pc
	movl $0, irq_d1
	movl pc, %eax
	movl %eax, cur_pc
	movl pc_hi, %eax
	movl %eax, cur_hi
	movl ds_next, %eax
	movl %eax, ds_cur
	movl $EXC_INT, %eax
	jmp exc_raise

# ------------------------------------------------------------------ exceptions

# exc_raise(eax=ExcCode) -- for the instruction at cur_pc (ds_cur says
# whether it sits in a delay slot).  Never returns.
	.globl exc_raise
exc_raise:
	movl loop_esp, %esp
	call fetch_flush_latch
	.ifdef DEBUG
	call exc_log
	.endif
	movl $4, %ecx			# entry cost: 3 cycles from decode (BREAK,
	cmpl $EXC_SYS, %eax		# SYSCALL, RI, CpU), 4 from execute
	jb 6f				# (n64-systemtest "Timing: Exceptions")
	cmpl $EXC_CPU, %eax
	ja 6f
	movl $3, %ecx
6:	addl %ecx, cyc_lo
	adcl $0, cyc_hi
	movl cop0+C0_CAUSE*4, %ecx
	cmpl $EXC_CPU, %eax		# CE is only meaningful (kept) for CpU
	je 5f				# (and for exc_ri_ce)
	cmpl $0, exc_keep_ce
	jne 5f
	andl $~0x30000000, %ecx
5:	movl $0, exc_keep_ce
	shll $2, %eax
	andl $~(0x7C | CAUSE_BD), %ecx
	orl %eax, %ecx
	movl $0x180, %edx		# general vector offset
	testl $ST_EXL, cop0+C0_STATUS*4
	jnz 2f				# nested: EPC and BD unchanged, 0x180
	movl tlb_refill, %eax		# refill: 0x000, 64-bit refill: 0x080
	testl %eax, %eax
	jz 1f
	decl %eax
	shll $7, %eax
	movl %eax, %edx
1:	movl cur_pc, %eax		# EPC: the instruction, or its branch
	movl cur_hi, %ebx
	cmpl $0, ds_cur
	je 3f
	subl $4, %eax
	sbbl $0, %ebx
	orl $CAUSE_BD, %ecx
3:	movl %eax, cop0+C0_EPC*4
	movl %ebx, cop0_hi+C0_EPC*4
	orl $ST_EXL, cop0+C0_STATUS*4
2:	movl %ecx, cop0+C0_CAUSE*4
	movl $0, tlb_refill
	movl $0x80000000, %eax		# vector base: BEV selects the boot ROM
	testl $ST_BEV, cop0+C0_STATUS*4
	jz 4f
	movl $0xBFC00200, %eax
4:	addl %edx, %eax			# (vectors are sign-extended KSEG0/1)
	movl %eax, pc
	movl $-1, pc_hi
	addl $4, %eax
	movl %eax, npc
	movl $-1, npc_hi
	movl $0, ds_next
	call fetch_flush
	jmp .Lstep

# cpu_exception(eax=code, edx=epc | 1 if in a delay slot) -- the common
# code's interface (unused by the LLE devices, kept for the linker)
	.globl cpu_exception
cpu_exception:
	movl %edx, %ecx
	andl $1, %ecx
	movl %ecx, ds_cur
	andl $~3, %edx
	testl %ecx, %ecx
	jz 1f
	addl $4, %edx
1:	movl %edx, cur_pc
	sarl $31, %edx
	movl %edx, cur_hi
	jmp exc_raise

# exc_cpu(eax=coprocessor) -- Coprocessor Unusable
	.globl exc_cpu
exc_cpu:
	shll $28, %eax
	movl cop0+C0_CAUSE*4, %edx
	andl $~0x30000000, %edx
	orl %eax, %edx
	movl %edx, cop0+C0_CAUSE*4
	movl $EXC_CPU, %eax
	jmp exc_raise

# exc_ri_ce(eax = coprocessor) -- Reserved Instruction with Cause.CE set
	.globl exc_ri_ce
exc_ri_ce:
	shll $28, %eax
	movl cop0+C0_CAUSE*4, %edx
	andl $~0x30000000, %edx
	orl %eax, %edx
	movl %edx, cop0+C0_CAUSE*4
	movl $1, exc_keep_ce
	movl $EXC_RI, %eax
	jmp exc_raise

	.globl exc_ri
exc_ri:
	movl $EXC_RI, %eax
	jmp exc_raise

# ------------------------------------------------------------------ fetch

# fetch(eax=vaddr) -> eax = instruction word, through the I-cache for
# cached segments.  The translation of the last page fetched from is kept
# until the mapping may change (TLB writes, Status, EntryHi, exceptions).
	.bss
fe_vpage:	.space 4		# vaddr >> 12 of the kept page, or -1
fe_delta:	.space 4		# physical - virtual for that page
fe_cached:	.space 4
fe_re:		.space 4		# Reverse Endian fetch
fe_vhi:		.space 4		# high word of the kept page's address
	.text
	.globl fetch_flush
fetch_flush:
	movl $-1, fe_vpage
	ret
fetch:					# (edx:eax = virtual address)
	testb $3, %al
	jnz 9f
	movl %eax, %ecx
	shrl $12, %ecx
	cmpl fe_vpage, %ecx
	jne 8f
	cmpl fe_vhi, %edx
	je 1f
8:	pushl %eax			# translate the page
	movl %edx, fe_vhi
	movl %ecx, fe_vpage
	movl $ACC_FETCH, %ecx
	movl $-1, fe_vpage		# (in case xlat faults)
	call xlat
	popl %edx			# vaddr low
	movl %eax, %ecx
	subl %edx, %ecx
	movl %ecx, fe_delta
	movl xa_cached, %ecx
	movl %ecx, fe_cached
	pushl %edx
	call re_on
	setnz %cl
	movzbl %cl, %ecx
	movl %ecx, fe_re
	popl %eax
	movl %eax, %ecx
	shrl $12, %ecx
	movl %ecx, fe_vpage
1:	movl %eax, %edx
	addl fe_delta, %edx		# physical
	cmpl $0, fe_re			# Reverse Endian: words of a doubleword
	je 3f				# swap places
	xorl $4, %eax
	xorl $4, %edx
3:	cmpl $0, fe_cached
	je 2f
	jmp ic_fetch			# (eax = vaddr, edx = paddr)
2:	pushl %edx
	call uc_charge
	popl %eax
	jmp rd32
9:	movl $ACC_FETCH, %ecx		# misaligned PC: AdEL, EPC = the PC
	jmp addr_error

# ------------------------------------------------------------------ dispatch

	.section .rodata
	.balign 4
	.globl op_primary
op_primary:
	.long op_special, op_regimm, op_j, op_jal, op_beq, op_bne, op_blez, op_bgtz
	.long op_addi, op_addiu, op_slti, op_sltiu, op_andi, op_ori, op_xori, op_lui
	.long op_cop0, op_cop1, op_cop2, op_cop3, op_beql, op_bnel, op_blezl, op_bgtzl
	.long op_daddi, op_daddiu, op_ldl, op_ldr, exc_ri, exc_ri, exc_ri, exc_ri
	.long op_lb, op_lh, op_lwl, op_lw, op_lbu, op_lhu, op_lwr, op_lwu
	.long op_sb, op_sh, op_swl, op_sw, op_sdl, op_sdr, op_swr, op_cache
	.long op_ll, op_lwc1, op_lwc2, exc_ri, op_lld, op_ldc1, op_ldc2, op_ld
	.long op_sc, op_swc1, op_swc2, exc_ri, op_scd, op_sdc1, op_sdc2, op_sd
	.text

# ------------------------------------------------------------------ modes

# mode_64() -> ZF clear if 64-bit addressing/operations are enabled in the
# current mode (kernel: KX, supervisor: SX, user: UX)
	.globl mode_64, mode_kernel
mode_64:
	movl cop0+C0_STATUS*4, %eax
	testl $ST_EXL|ST_ERL, %eax
	jnz 1f
	movl %eax, %edx
	andl $ST_KSU, %edx
	jz 1f
	cmpl $0x08, %edx
	je 2f
	testl $ST_UX, %eax		# user (and the undefined KSU = 3)
	ret
1:	testl $ST_KX, %eax
	ret
2:	testl $ST_SX, %eax
	ret

# mode_kernel() -> ZF clear in kernel mode
mode_kernel:
	movl cop0+C0_STATUS*4, %eax
	testl $ST_EXL|ST_ERL, %eax
	jnz 1f
	testl $ST_KSU, %eax
	jnz 2f
1:	orl $1, %eax			# ZF clear
	ret
2:	xorl %eax, %eax			# ZF set
	ret

# need64 -- 64-bit integer instructions: Reserved Instruction in user or
# supervisor mode without UX/SX (kernel mode always allows them)
	.globl need64
need64:
	call mode_kernel
	jnz 1f
	call mode_64
	jz exc_ri
1:	ret

# ------------------------------------------------------------------ COP0

	.section .rodata
	.balign 4
# write masks (low word, high word) and kind: 0 plain, 1 64-bit register
c0_wmask:
	.long 0x8000003F	# 0 Index (P writable too)
	.long 0			# 1 Random
	.long 0x3FFFFFFF	# 2 EntryLo0
	.long 0x3FFFFFFF	# 3 EntryLo1
	.long 0xFF800000	# 4 Context: PTEBase (BadVPN2 read-only)
	.long 0x01FFE000	# 5 PageMask
	.long 0x0000003F	# 6 Wired
	.long 0			# 7
	.long 0			# 8 BadVAddr
	.long 0xFFFFFFFF	# 9 Count
	.long 0xFFFFE0FF	# 10 EntryHi
	.long 0xFFFFFFFF	# 11 Compare
	.long 0xFF57FFFF	# 12 Status
	.long 0x00000300	# 13 Cause: IP1..IP0
	.long 0xFFFFFFFF	# 14 EPC
	.long 0			# 15 PRId
	.long 0x0F00800F	# 16 Config: EP, BE, CU, K0
	.long 0xFFFFFFFF	# 17 LLAddr
	.long 0xFFFFFFFB	# 18 WatchLo
	.long 0x0000000F	# 19 WatchHi
	.long 0x00000000	# 20 XContext: PTEBase is in the high word
	.long 0, 0, 0, 0, 0
	.long 0x000000FF	# 26 ParityError
	.long 0			# 27 CacheErr
	.long 0xFFFFFFFF	# 28 TagLo
	.long 0			# 29 TagHi
	.long 0xFFFFFFFF	# 30 ErrorEPC
	.long 0
c0_wmask_hi:
	.long 0, 0, 0, 0
	.long 0xFFFFFFFF	# 4 Context PTEBase
	.long 0, 0, 0, 0, 0
	.long 0xC00000FF	# 10 EntryHi: R, VPN2 39:32
	.long 0, 0, 0
	.long 0xFFFFFFFF	# 14 EPC
	.long 0, 0, 0, 0, 0
	.long 0xFFFFFFFE	# 20 XContext PTEBase (bits 63:33)
	.long 0, 0, 0, 0, 0, 0, 0, 0, 0
	.long 0xFFFFFFFF	# 30 ErrorEPC
	.long 0
# registers that do not exist: reads return the last COP0 write
c0_unused:
	.byte 0,0,0,0,0,0,0,1, 0,0,0,0,0,0,0,0, 0,0,0,0,0,1,1,1, 1,1,0,0,0,0,0,1
	.text

# c0_read(eax=register) -> edx:eax (64-bit value as DMFC0 sees it)
	.globl c0_read
c0_read:
	cmpb $0, c0_unused(%eax)
	jne 7f
	cmpl $C0_RANDOM, %eax
	je 1f
	cmpl $C0_COUNT, %eax
	je 2f
	cmpl $C0_TAGHI, %eax
	je 8f
	movl cop0_hi(,%eax,4), %edx
	movl cop0(,%eax,4), %eax
	ret
1:	call random_now
	xorl %edx, %edx
	ret
2:	call count_now
	xorl %edx, %edx
	ret
7:	movl c0_latch, %eax
	movl c0_latch+4, %edx
	ret
8:	xorl %eax, %eax			# TagHi: always 0
	xorl %edx, %edx
	ret

# random_now() -> eax: Random counts down once per instruction from 31 to
# Wired, then wraps to 31 (Wired > 31: it counts down over 0..63 instead)
	.globl random_now
random_now:
	pushl %ebx
	movl icount, %eax
	subl rnd_base, %eax
	movl cop0+C0_WIRED*4, %ebx
	jns 2f				# a Wired write not landed yet: the old
	movl icount, %eax		# count and bound (n64-systemtest
	subl rnd_base_old, %eax		# "Random (read early)")
	movl rnd_wired_old, %ebx
2:
	movl $32, %ecx
	subl %ebx, %ecx			# period 32 - Wired
	jg 1f
	addl $64, %ecx			# Wired > 31: 31..0, 63..Wired: 96 - Wired
1:	xorl %edx, %edx
	divl %ecx
	movl $31, %eax
	subl %edx, %eax
	andl $63, %eax
	popl %ebx
	ret
# c0_write(eax=register, edx:ecx = value (high:low))
	.globl c0_write
c0_write:
	movl %ecx, c0_latch
	movl %edx, c0_latch+4
	cmpl $C0_COUNT, %eax
	je .Lw_count
	cmpl $C0_COMPARE, %eax
	je .Lw_compare
	cmpl $C0_WIRED, %eax
	je .Lw_wired
	pushl %ebx
	movl c0_wmask(,%eax,4), %ebx	# low word
	andl %ebx, %ecx
	notl %ebx
	andl cop0(,%eax,4), %ebx
	orl %ebx, %ecx
	movl %ecx, cop0(,%eax,4)
	movl c0_wmask_hi(,%eax,4), %ebx	# high word
	andl %ebx, %edx
	notl %ebx
	andl cop0_hi(,%eax,4), %ebx
	orl %ebx, %edx
	movl %edx, cop0_hi(,%eax,4)
	popl %ebx
	cmpl $C0_STATUS, %eax
	je .Lw_status
	cmpl $C0_ENTRYHI, %eax
	je fetch_flush			# ASID may change the mapping
	cmpl $C0_CONFIG, %eax
	je fetch_flush			# K0: kseg0 cacheability
	ret
.Lw_status:
	call fetch_flush
	jmp fpu_mode			# FR may have changed (fpu.s)
.Lw_count:				# it lands two cycles later; reads
	movl cyc_lo, %eax		# before that see the value written, and
	andl $1, %eax			# Count moves on from there (n64-systemtest
	movl %eax, count_ph		# "MTC0/MFC0 COUNT hazards", "Half cycle
	movl %ecx, cnt_val		# calibration")
	movl cyc_lo, %eax
	addl $2, %eax
	movl %eax, cnt_land
	movl $1, cnt_pend
	pushl %ecx
	call time_now
	popl %ecx
	subl %eax, %ecx
	decl %ecx
	movl %ecx, count_off
	jmp timer_resched
.Lw_compare:
	movl %ecx, cop0+C0_COMPARE*4
	andl $~CAUSE_IP7, cop0+C0_CAUSE*4
	jmp timer_resched
.Lw_wired:
	movl rnd_base, %eax
	movl %eax, rnd_base_old
	movl cop0+C0_WIRED*4, %eax
	movl %eax, rnd_wired_old
	andl $63, %ecx
	movl %ecx, cop0+C0_WIRED*4
	movl icount, %eax		# Random restarts at 31 once the write
	addl $2, %eax			# lands, two pipeline stages later
	movl %eax, rnd_base		# (n64-systemtest "Random (decrement)")
	ret

# COP0 instructions.  In user/supervisor mode they need Status.CU0.
op_cop0:
	call mode_kernel
	jnz 1f
	testl $ST_CU0, cop0+C0_STATUS*4
	jnz 1f
	xorl %eax, %eax
	jmp exc_cpu
1:	F_RS %eax
	cmpl $16, %eax
	jae .Lc0_co
	cmpl $0, %eax
	je .Lmfc0
	cmpl $1, %eax
	je .Ldmfc0
	cmpl $4, %eax
	je .Lmtc0
	cmpl $5, %eax
	je .Ldmtc0
	cmpl $2, %eax			# CFC0, CTC0, BC0: no effect on the VR4300
	je 9f
	cmpl $6, %eax
	je 9f
	cmpl $8, %eax
	je 9f
	jmp exc_ri
9:	ret
.Lmfc0:
	F_RD %eax
	call c0_read
	F_RT %ecx
	SETG32 %ecx
	ret
.Ldmfc0:
	call need64
	F_RD %eax
	call c0_read
	F_RT %ecx
	SETG %ecx
	ret
.Lmtc0:					# MTC0 transfers all 64 bits of rt too
	F_RT %eax
	movl gpr(,%eax,8), %ecx
	movl gpr+4(,%eax,8), %edx
	F_RD %eax
	jmp c0_write
.Ldmtc0:
	call need64
	F_RT %eax
	movl gpr(,%eax,8), %ecx
	movl gpr+4(,%eax,8), %edx
	F_RD %eax
	jmp c0_write
.Lc0_co:
	movl %ebx, %eax
	andl $63, %eax
	cmpl $0x01, %eax
	je tlb_r
	cmpl $0x02, %eax
	je tlb_wi
	cmpl $0x06, %eax
	je tlb_wr
	cmpl $0x08, %eax
	je tlb_p
	cmpl $0x18, %eax
	je .Leret
	cmpl $0x10, %eax		# (0x10 is Reserved; others are no-ops)
	je exc_ri
	cmpl $0x20, %eax		# emux (emulator extensions): hardware
	je emux_detect			# treats undefined functions as NOPs
	cmpl $0x25, %eax
	je emux_log
	cmpl $0x2C, %eax
	je emux_ioctl
	ret

.Leret:					# ERET: no delay slot; it refills the
	call fetch_flush_latch
	addl $2, cyc_lo			# pipeline: two more cycles (n64-systemtest
	adcl $0, cyc_hi			# "Timing: Exceptions" round trips)
	movl cop0+C0_STATUS*4, %eax
	testl $ST_ERL, %eax
	jz 1f
	andl $~ST_ERL, %eax
	movl cop0+C0_ERROREPC*4, %edx
	movl cop0_hi+C0_ERROREPC*4, %ecx
	jmp 2f
1:	andl $~ST_EXL, %eax
	movl cop0+C0_EPC*4, %edx
	movl cop0_hi+C0_EPC*4, %ecx
2:	movl %eax, cop0+C0_STATUS*4
	movl %edx, pc
	movl %ecx, pc_hi
	addl $4, %edx
	adcl $0, %ecx
	movl %edx, npc
	movl %ecx, npc_hi
	movl $0, ds_next
	movl $0, llbit
	jmp fetch_flush

# ------------------------------------------------------------------ emux

# XDETECT: rd (bits 24:20) = the supported functions among 0x20..0x3F
emux_detect:
	movl %ebx, %ecx
	shrl $20, %ecx
	andl $31, %ecx
	movl $0x1001, %eax		# 0x20 XDETECT, 0x2C XIOCTL
	.ifdef DEBUG
	orl $0x20, %eax			# 0x25 XLOG (debug builds print)
	.endif
	xorl %edx, %edx
	SETG %ecx
	ret

# XLOG: print the rt (bits 19:15) bytes at the address in rd (bits 24:20)
emux_log:
	.ifdef DEBUG
	pushl %esi
	pushl %edi
	movl %ebx, %eax
	shrl $20, %eax
	andl $31, %eax
	movl gpr(,%eax,8), %esi		# virtual address
	movl %ebx, %eax
	shrl $15, %eax
	andl $31, %eax
	movl gpr(,%eax,8), %edi		# length
	cmpl $4096, %edi
	jbe 1f
	movl $4096, %edi
1:	xorl %ecx, %ecx
2:	cmpl %edi, %ecx
	jae 3f
	pushl %ecx
	leal (%esi,%ecx), %eax
	call lsu_peek8			# eax = byte (no exceptions: 0 if unmapped)
	popl %ecx
	movb %al, xlog_buf(%ecx)
	incl %ecx
	jmp 2b
3:	movl $2, %eax
	movl $xlog_buf, %edx
	call plat_write
	popl %edi
	popl %esi
	.endif
	ret

# XIOCTL: 1 = exit (test run finished), 2 = "fast" (nothing to do)
emux_ioctl:
	movl %ebx, %eax
	shrl $6, %eax
	andl $0x1FF, %eax
	cmpl $1, %eax
	jne 1f
	movl $EXIT_OK, %eax
	jmp core_exit
1:	ret

	.ifdef DEBUG
	.bss
xlog_buf:	.space 4096
	.text

# exc_log -- the first exceptions, for debugging (preserves eax)
exc_log:
	cmpl $200000, exc_logged
	jae 9f
	cmpl $EXC_INT, %eax
	je 9f
	incl exc_logged
	DMSG "cpu: exception "
	DHEX %eax
	DMSG " at "
	DHEX cur_pc
	DMSG " insn "
	DHEX %ebx
	DMSG " ds "
	DHEX ds_cur
	DNL
9:	ret
	.bss
exc_logged:	.space 4
	.text
	.endif

# ------------------------------------------------------------------ for common code

	.globl slice_cut, code_write, code_range_written
slice_cut:
code_write:
code_range_written:
	ret
