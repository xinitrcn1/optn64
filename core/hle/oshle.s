# optn64 HLE core: native replacements of libultra functions.
#
# unit.s (hle_probe) recognises a function at a unit's entry, either
# structurally (cache maintenance: return at once) or by the exact words of
# its opening (the libc routines libultra ships: bzero, bcopy; their two
# instruction schedules in the SDKs seen so far).  The entry block then
# calls the native routine through hle_thunk; a routine that declines
# (eax = 0: say an address outside RDRAM) lets the original code run.
# Routines read their arguments from gpr[] and leave only what the MIPS
# routine would (callers may not rely on temporaries).

	.include "defs.inc"

	.set RDRAM_SIZE, 0x00800000

	.section .rodata
	.balign 4
	# signatures: .long kind, nwords, words...; kind 0 ends the table
	.globl hle_sigs
hle_sigs:
	.long 2, 9	# bzero, PM / MP3 schedule
	.long 0x00041823, 0x28a1000c, 0x1420001d, 0x00000000, 0x30630003
	.long 0x10600003, 0x00a32823, 0xa8800000, 0x00832021
	.long 2, 8	# bzero, OoT / Smash schedule
	.long 0x28a1000c, 0x1420001d, 0x00041823, 0x30630003, 0x10600003
	.long 0x00a32823, 0xa8800000, 0x00832021
	.long 3, 12	# bcopy, PM / MP3 schedule
	.long 0x10c0001b, 0x00a03821, 0x10850019, 0x00000000, 0x00a4082a
	.long 0x14200007, 0x00000000, 0x00861020, 0x00a2082a, 0x10200003
	.long 0x00000000, 0x1000005c
	.long 3, 11	# bcopy, OoT / Smash schedule
	.long 0x10c0001a, 0x00a03825, 0x10850018, 0x00a4082a, 0x54200008
	.long 0x28c10010, 0x00861020, 0x00a2082a, 0x50200004, 0x28c10010
	.long 0x1000005b
	.long 0
	.globl hle_fn
hle_fn:	.long 0, 0, hle_bzero, hle_bcopy	# by kind
	.text

# hle_thunk(eax=routine) -- like the helper thunks: off the guest stack, at
# the core's x87 precision; eax back from the routine
	.globl hle_thunk
hle_thunk:
	popl thunk_ret
	movl %esp, gpr+29*8
	movl %ebp, gpr+30*8
	movl host_sp, %esp
	fldcw fpu_cw
	call *%eax
	fldcw fpu_cw_s
	movl gpr+29*8, %esp
	movl gpr+30*8, %ebp
	jmp *thunk_ret

# rd_range(eax=guest address, ecx=length) -> CF clear and eax = physical
# address if [address, address + length) is KSEG0/KSEG1 RDRAM
rd_range:
	movl %eax, %edx
	subl $0x80000000, %edx
	cmpl $0x40000000, %edx		# KSEG0 or KSEG1
	jae 9f
	andl $0x1FFFFFFF, %edx
	leal (%edx,%ecx), %eax
	cmpl $RDRAM_SIZE, %eax
	ja 9f
	movl %edx, %eax
	clc
	ret
9:	stc
	ret

# hle_bzero -- bzero(a0 = dst, a1 = length)
hle_bzero:
	pushl %edi
	movl gpr+5*8, %ecx
	testl %ecx, %ecx
	jle 8f				# (the MIPS routine stores nothing either)
	movl gpr+4*8, %eax
	call rd_range
	jc 9f
	pushl %eax
	pushl %ecx
	leal rdram(%eax), %edi		# host = guest physical (word-native)
	xorl %eax, %eax
1:	testl $3, %edi			# head bytes
	jz 2f
	movl %edi, %edx
	xorl $3, %edx
	movb %al, (%edx)
	incl %edi
	decl %ecx
	jnz 1b
	jmp 4f
2:	movl %ecx, %edx			# words, then tail bytes
	shrl $2, %ecx
	rep stosl
	movl %edx, %ecx
	andl $3, %ecx
	jz 4f
3:	movl %edi, %edx
	xorl $3, %edx
	movb %al, (%edx)
	incl %edi
	decl %ecx
	jnz 3b
4:	popl %ecx
	popl %eax
	pushl %ecx
	call code_range_written
	popl %ecx
	shrl $3, %ecx			# a token charge
	subl %ecx, cyc_left
8:	movl $1, %eax
	popl %edi
	ret
9:	xorl %eax, %eax
	popl %edi
	ret

# hle_bcopy -- bcopy(a0 = src, a1 = dst, a2 = length), overlap-safe
hle_bcopy:
	pushl %ebx
	pushl %esi
	pushl %edi
	movl gpr+6*8, %ecx
	testl %ecx, %ecx
	jz 8f
	js 9f				# (negative: let the MIPS code decide)
	movl gpr+4*8, %eax
	call rd_range
	jc 9f
	movl %eax, %esi			# src phys
	movl gpr+5*8, %eax
	call rd_range
	jc 9f
	movl %eax, %ebx			# dst phys
	cmpl %esi, %ebx
	je 8f
	pushl %ecx
	jb 5f				# dst below src: forwards
	leal (%esi,%ecx), %eax
	cmpl %eax, %ebx
	jae 5f				# no overlap: forwards
	leal -1(%esi,%ecx), %esi	# overlapping, dst above: bytes backwards
	leal -1(%ebx,%ecx), %edi
1:	movl %esi, %edx
	xorl $3, %edx
	movb rdram(%edx), %al
	movl %edi, %edx
	xorl $3, %edx
	movb %al, rdram(%edx)
	decl %esi
	decl %edi
	decl %ecx
	jnz 1b
	jmp 7f
5:	movl %ebx, %edi			# forwards
	movl %esi, %eax
	xorl %edi, %eax
	testl $3, %eax
	jnz 6f				# different alignment: bytes
2:	testl $3, %esi			# head bytes up to a word boundary
	jz 3f
	movl %esi, %edx
	xorl $3, %edx
	movb rdram(%edx), %al
	movl %edi, %edx
	xorl $3, %edx
	movb %al, rdram(%edx)
	incl %esi
	incl %edi
	decl %ecx
	jnz 2b
	jmp 7f
3:	movl %ecx, %edx			# whole words: host dwords match
	shrl $2, %ecx
	addl $rdram, %esi
	addl $rdram, %edi
	rep movsl
	subl $rdram, %esi
	subl $rdram, %edi
	movl %edx, %ecx
	andl $3, %ecx
	jz 7f
6:	movl %esi, %edx			# bytes
	xorl $3, %edx
	movb rdram(%edx), %al
	movl %edi, %edx
	xorl $3, %edx
	movb %al, rdram(%edx)
	incl %esi
	incl %edi
	decl %ecx
	jnz 6b
7:	popl %ecx
	movl %ebx, %eax
	pushl %ecx
	call code_range_written
	popl %ecx
	shrl $3, %ecx
	subl %ecx, cyc_left
8:	movl $1, %eax
	popl %edi
	popl %esi
	popl %ebx
	ret
9:	xorl %eax, %eax
	popl %edi
	popl %esi
	popl %ebx
	ret
