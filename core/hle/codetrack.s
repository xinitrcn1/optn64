# optn64 core: compiled-code tracking shared by both CPU back ends.
#
# Compiled code is tracked per 256-byte line of RDRAM (line_code) and per
# registered range (units, or single blocks): a store or DMA into a line
# holding code kills every range overlapping it (its blk_tab entries are
# cleared) and makes the page fast-write again once none of its lines hold
# code.  The HLE core's function units (core/hle/unit.s) and the template
# block recompiler (cpu.s rec_block) both register here.

	.include "defs.inc"

	.set RDRAM_SIZE,	0x00800000
	.set MAXU,		16384		# registry of compiled ranges

	.bss
	.balign 4
u_lo:		.space MAXU*4		# phys ranges of live code
u_hi:		.space MAXU*4
	.globl nunits, line_code, jit_full
nunits:		.space 4
jit_full:	.space 4		# registry full: flush at the next compile
line_code:	.space RDRAM_SIZE/256	# 1: compiled code in this line
	.ifdef HLE
	.set MAXD, 4096			# code inlined into units (unit.s try_inline)
	.balign 4
d_lo:		.space MAXD*4		# phys range the inlined code came from
d_hi:		.space MAXD*4
d_u:		.space MAXD*4		# registry index of the unit holding it
ndeps:		.space 4
	.endif

	.text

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

	.ifdef HLE
# unit_dep(eax=phys lo, edx=phys hi) -- the unit registered last holds code
# inlined from [lo, hi): a write there kills it too (the range is marked)
	.globl unit_dep
unit_dep:
	cmpl $0, jit_full		# (the unit may not be registered)
	jne 9f
	pushl %eax
	pushl %edx
	call mark_lines
	popl %edx
	popl %eax
	movl ndeps, %ecx
	cmpl $MAXD, %ecx
	jae 1f
	movl %eax, d_lo(,%ecx,4)
	movl %edx, d_hi(,%ecx,4)
	movl nunits, %eax
	decl %eax
	movl %eax, d_u(,%ecx,4)
	incl ndeps
9:	ret
1:	movl $1, jit_full
	ret
	.endif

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
	call kill_unit
2:	incl %ebx
	jmp 1b
3:
	.ifdef HLE
	xorl %esi, %esi			# units holding code inlined from it
5:	cmpl ndeps, %esi
	jae 3f
	movl d_lo(,%esi,4), %eax
	movl d_hi(,%esi,4), %edx
	cmpl %eax, %edx
	je 6f
	leal 256(%ebp), %ecx
	cmpl %ecx, %eax
	jae 6f
	cmpl %ebp, %edx
	jbe 6f
	movl $0, d_lo(,%esi,4)		# (once)
	movl $0, d_hi(,%esi,4)
	movl d_u(,%esi,4), %ebx
	movl u_lo(,%ebx,4), %eax
	movl u_hi(,%ebx,4), %edx
	cmpl %eax, %edx
	je 6f
	call kill_unit
6:	incl %esi
	jmp 5b
3:
	.endif
	movl %ebp, %eax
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

# kill_unit(ebx=registry index, eax/edx=its range) -- forget its entry points
kill_unit:
	.ifdef HLE
	call kill_stubs			# linked jumps into it now forward
	.endif
	leal blk_tab(%eax), %edi
	movl %edx, %ecx
	subl %eax, %ecx
	shrl $2, %ecx
	xorl %eax, %eax
	rep stosl
	movl $0, u_lo(,%ebx,4)
	movl $0, u_hi(,%ebx,4)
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
	.ifdef HLE
	movl $0, ndeps
	.endif
	movl $line_code, %edi
	movl $RDRAM_SIZE/256/4, %ecx
	xorl %eax, %eax
	rep stosl
	popl %edi
	ret

	.ifdef HLE
# kill_stubs(eax=phys lo, edx=phys hi) -- every unit entry stub in the range
# becomes "call dead_entry": jumps linked straight to it (opt_far) then
# look the address up again instead of running dead code.  Unit stubs are
# recognised by their KSEG0 header word.  Keeps every register.
kill_stubs:
	pushl %eax
	pushl %ecx
	pushl %edx
	pushl %esi
	pushl %edi
	movl %eax, %ecx
1:	cmpl %edx, %ecx
	jae 9f
	movl blk_tab(%ecx), %edi
	testl %edi, %edi
	jz 2f
	movl -4(%edi), %esi
	subl $0x80000000, %esi
	cmpl $RDRAM_SIZE, %esi
	jae 2f
	movb $0xE8, (%edi)		# call dead_entry
	movl $dead_entry-5, %esi
	subl %edi, %esi
	movl %esi, 1(%edi)
2:	addl $4, %ecx
	jmp 1b
9:	popl %edi
	popl %esi
	popl %edx
	popl %ecx
	popl %eax
	ret

# dead_entry -- reached from a killed entry stub with its return address
# (stub + 5) on the guest stack: find the code compiled for the stub's
# address now; if there is some, the stub jumps there from now on, else the
# dispatcher compiles it.  Uses eax/ecx/edx only (not guest state here).
	.bss
dead_ret:	.space 4
	.text
	.globl dead_entry
dead_entry:
	popl dead_ret
	movl dead_ret, %eax
	movl -9(%eax), %eax		# header word of the stub
	leal 0x80000000(%eax), %edx
	cmpl $RDRAM_SIZE, %edx
	jae 1f
	movl blk_tab(%edx), %ecx
	testl %ecx, %ecx
	jz 1f
	cmpl %eax, -4(%ecx)
	jne 1f
	movl dead_ret, %edx		# the stub becomes "jmp new entry"
	movb $0xE9, -5(%edx)
	movl %ecx, %eax
	subl %edx, %eax
	movl %eax, -4(%edx)
	jmp *%ecx
1:	movl %eax, pc			# not compiled: the dispatcher
	movl %esp, gpr+29*8
	movl %ebp, gpr+30*8
	movl host_sp, %esp
	ret
	.endif
